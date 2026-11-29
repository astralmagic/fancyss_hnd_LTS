package main

import (
	"bufio"
	"context"
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"sync"
	"time"
)

type match struct {
	order  int
	action string
}

type pattern struct {
	match
	contains string
	regex    *regexp.Regexp
}

type policy struct {
	exact    map[string]match
	suffix   map[string]match
	patterns []pattern
}

func readPolicy(r io.Reader) (policy, error) {
	p := policy{exact: make(map[string]match), suffix: make(map[string]match)}
	scanner := bufio.NewScanner(r)
	for order := 0; scanner.Scan(); order++ {
		action, token, ok := strings.Cut(scanner.Text(), "\t")
		if !ok || (action != "pass" && action != "reject" && action != "force") {
			return p, fmt.Errorf("invalid action at line %d", order+1)
		}
		kind, value, ok := strings.Cut(token, ":")
		if !ok {
			kind, value = "keyword", token
		}
		if value == "" {
			return p, fmt.Errorf("empty domain token at line %d", order+1)
		}
		m := match{order: order, action: action}
		switch kind {
		case "full", "domain":
			table := p.exact
			if kind == "domain" {
				table = p.suffix
			}
			key := strings.ToLower(strings.TrimSuffix(value, "."))
			if _, exists := table[key]; !exists {
				table[key] = m
			}
		case "keyword":
			p.patterns = append(p.patterns, pattern{match: m, contains: strings.ToLower(value)})
		case "regexp":
			re, err := regexp.Compile(value)
			if err != nil {
				return p, fmt.Errorf("invalid domain pattern at line %d: %w", order+1, err)
			}
			p.patterns = append(p.patterns, pattern{match: m, regex: re})
		default:
			return p, fmt.Errorf("unknown domain token at line %d", order+1)
		}
	}
	return p, scanner.Err()
}

func (p policy) action(name string) string {
	best, found := p.exact[name]
	for suffix := name; ; {
		if candidate, ok := p.suffix[suffix]; ok && (!found || candidate.order < best.order) {
			best, found = candidate, true
		}
		_, remainder, more := strings.Cut(suffix, ".")
		if !more {
			break
		}
		suffix = remainder
	}
	for _, candidate := range p.patterns {
		if found && candidate.order >= best.order {
			break
		}
		if (candidate.regex != nil && candidate.regex.MatchString(name)) ||
			(candidate.regex == nil && strings.Contains(name, candidate.contains)) {
			return candidate.action
		}
	}
	return best.action
}

// Only a standard, single-question IN AAAA lookup can be answered locally.
func aaaaQuestion(query []byte) (name string, end int, ok bool) {
	if len(query) < 17 || query[2]&0xf8 != 0 || binary.BigEndian.Uint16(query[4:6]) != 1 {
		return "", 0, false
	}
	var labels []string
	for pos := 12; pos < len(query) && pos <= 267; {
		n := int(query[pos])
		pos++
		if n == 0 {
			if pos+4 <= len(query) && binary.BigEndian.Uint32(query[pos:pos+4]) == 28<<16|1 {
				return strings.ToLower(strings.Join(labels, ".")), pos + 4, true
			}
			break
		}
		if n > 63 || pos+n >= len(query) {
			break
		}
		label := string(query[pos : pos+n])
		if strings.Contains(label, ".") {
			break
		}
		labels = append(labels, label)
		pos += n
	}
	return "", 0, false
}

func responseHeader(query []byte, flags byte, end int) []byte {
	response := append([]byte(nil), query[:end]...)
	response[2] = 0x80 | query[2]&0x79 // QR, opcode and RD
	response[3] = 0x80 | flags         // RA and RCODE
	clear(response[6:12])
	return response
}

type relay struct {
	policy   policy
	upstream string
	markIPv6 func([]byte) error
}

const timeout = 4 * time.Second

func (r relay) answer(query []byte, network string) []byte {
	if len(query) < 12 || query[2]&0x80 != 0 {
		return nil
	}
	name, end, isAAAA := aaaaQuestion(query)
	action := ""
	if isAAAA {
		action = r.policy.action(name)
	}
	if action == "reject" {
		return responseHeader(query, 0, end)
	}
	reply, err := exchange(network, r.upstream, query)
	if err == nil && len(reply) >= 12 && reply[0] == query[0] && reply[1] == query[1] && reply[2]&0x80 != 0 {
		if action == "force" {
			if err := r.markIPv6(reply); err != nil {
				return responseHeader(query, 2, end)
			}
		}
		return reply
	}
	reply = responseHeader(query, 2, 12) // SERVFAIL
	clear(reply[4:6])
	return reply
}

// Only answer records are used to learn IPv6 destinations. Compression
// pointers can be skipped here because the owner name is not needed.
func skipDNSName(packet []byte, offset int) (int, error) {
	for offset < len(packet) {
		n := int(packet[offset])
		switch {
		case n == 0:
			return offset + 1, nil
		case n <= 63:
			offset += 1 + n
		case n >= 192 && offset+1 < len(packet):
			return offset + 2, nil
		default:
			return 0, errors.New("invalid DNS name")
		}
	}
	return 0, io.ErrUnexpectedEOF
}

func ipv6AnswerIPSetCommands(packet []byte) (string, error) {
	if len(packet) < 12 {
		return "", io.ErrUnexpectedEOF
	}
	if packet[2]&0x02 != 0 || packet[3]&0x0f != 0 || binary.BigEndian.Uint16(packet[6:8]) == 0 {
		return "", nil // A truncated UDP response is retried over TCP.
	}
	if binary.BigEndian.Uint16(packet[4:6]) != 1 {
		return "", errors.New("expected one DNS question")
	}
	end, err := skipDNSName(packet, 12)
	if err != nil || end+4 > len(packet) {
		return "", io.ErrUnexpectedEOF
	}
	var commands strings.Builder
	offset := end + 4
	for count := int(binary.BigEndian.Uint16(packet[6:8])); count > 0; count-- {
		end, err = skipDNSName(packet, offset)
		if err != nil || end+10 > len(packet) {
			return "", io.ErrUnexpectedEOF
		}
		offset = end + 10 + int(binary.BigEndian.Uint16(packet[end+8:end+10]))
		if offset > len(packet) {
			return "", io.ErrUnexpectedEOF
		}
		if binary.BigEndian.Uint32(packet[end:end+4]) != 28<<16|1 {
			continue
		}
		if offset-end-10 != 16 {
			return "", errors.New("invalid AAAA record length")
		}
		addr := netip.AddrFrom16([16]byte(packet[end+10 : offset]))
		if addr.Is4In6() || !addr.IsGlobalUnicast() {
			continue
		}
		// Keep short DNS TTLs from expiring the per-packet UDP match immediately.
		const minIPSetTimeout, maxIPSetTimeout = 300, 2147483
		ttl := max(minIPSetTimeout, min(binary.BigEndian.Uint32(packet[end+4:end+8]), maxIPSetTimeout))
		fmt.Fprintf(&commands, "add fss_shunt_dns_net6 %s timeout %d\n", addr, ttl)
	}
	return commands.String(), nil
}

func markIPv6Ingress(packet []byte, ready string) error {
	commands, err := ipv6AnswerIPSetCommands(packet)
	if err != nil || commands == "" {
		return err
	}
	if _, err := os.Stat(ready); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "ipset", "-R", "-!")
	cmd.Stdin = strings.NewReader(commands + "COMMIT\n")
	return cmd.Run()
}

var udpBufPool = sync.Pool{
	New: func() any {
		buf := make([]byte, 65535)
		return &buf
	},
}

func exchange(network, address string, query []byte) ([]byte, error) {
	conn, err := net.DialTimeout(network, address, timeout)
	if err != nil {
		return nil, err
	}
	defer conn.Close()
	if err := conn.SetDeadline(time.Now().Add(timeout)); err != nil {
		return nil, err
	}
	if network == "tcp" {
		if err := writeTCP(conn, query); err != nil {
			return nil, err
		}
		return readTCP(conn)
	}
	if _, err := conn.Write(query); err != nil {
		return nil, err
	}
	bufPtr := udpBufPool.Get().(*[]byte)
	defer udpBufPool.Put(bufPtr)
	n, err := conn.Read(*bufPtr)
	if err != nil {
		return nil, err
	}
	return append([]byte(nil), (*bufPtr)[:n]...), nil
}

func readTCP(r io.Reader) ([]byte, error) {
	var length uint16
	if err := binary.Read(r, binary.BigEndian, &length); err != nil {
		return nil, err
	}
	if length < 12 {
		return nil, errors.New("invalid DNS packet length")
	}
	packet := make([]byte, length)
	_, err := io.ReadFull(r, packet)
	return packet, err
}

func writeTCP(w io.Writer, packet []byte) error {
	frame := make([]byte, 2, 2+len(packet))
	binary.BigEndian.PutUint16(frame, uint16(len(packet)))
	_, err := w.Write(append(frame, packet...))
	return err
}

func (r relay) serveUDP(conn net.PacketConn) error {
	workers := make(chan struct{}, 64)
	buf := make([]byte, 65535)
	udpConn, isUDP := conn.(*net.UDPConn)
	var oob []byte
	if isUDP {
		enableUDPPktInfo(udpConn)
		oob = make([]byte, 128)
	}
	for {
		var (
			n        int
			addr     net.Addr
			udpAddr  *net.UDPAddr
			replyOOB []byte
			err      error
		)
		if isUDP {
			var oobn int
			n, oobn, _, udpAddr, err = udpConn.ReadMsgUDP(buf, oob)
			if err == nil && oobn > 0 {
				replyOOB = replyPktInfoOOB(oob[:oobn])
			}
			addr = udpAddr
		} else {
			n, addr, err = conn.ReadFrom(buf)
		}
		if err != nil {
			return err
		}
		select {
		case workers <- struct{}{}:
		default:
			continue
		}
		query := append([]byte(nil), buf[:n]...)
		go func() {
			defer func() { <-workers }()
			response := r.answer(query, "udp")
			if response == nil {
				return
			}
			if isUDP && len(replyOOB) > 0 {
				if _, _, err := udpConn.WriteMsgUDP(response, replyOOB, udpAddr); err == nil {
					return
				}
			}
			_, _ = conn.WriteTo(response, addr)
		}()
	}
}

func (r relay) serveTCP(listener net.Listener) error {
	workers := make(chan struct{}, 64)
	for {
		conn, err := listener.Accept()
		if err != nil {
			return err
		}
		select {
		case workers <- struct{}{}:
		default:
			conn.Close()
			continue
		}
		go func() {
			defer func() { <-workers }()
			defer conn.Close()
			for {
				conn.SetDeadline(time.Now().Add(3 * timeout))
				query, err := readTCP(conn)
				if err != nil {
					return
				}
				reply := r.answer(query, "tcp")
				if reply == nil || writeTCP(conn, reply) != nil {
					return
				}
			}
		}()
	}
}

func main() {
	var path, address, upstream, ready string
	flag.StringVar(&path, "rules", "", "ordered shunt DNS policy file")
	flag.StringVar(&address, "listen", "", "DNS listen address")
	flag.StringVar(&upstream, "upstream", "", "local DNS resolver address")
	flag.StringVar(&ready, "ingress-ready", "", "file created after IPv6 firewall installation")
	check := flag.Bool("check", false, "validate the rule file and exit")
	flag.Parse()
	if path == "" || (!*check && (address == "" || upstream == "" || ready == "")) {
		flag.Usage()
		os.Exit(2)
	}
	file, err := os.Open(path)
	if err != nil {
		log.Fatal(err)
	}
	p, err := readPolicy(file)
	file.Close()
	if err != nil {
		log.Fatal(err)
	}
	if *check {
		return
	}
	udp, err := net.ListenPacket("udp", address)
	if err != nil {
		log.Fatal(err)
	}
	tcp, err := net.Listen("tcp", address)
	if err != nil {
		log.Fatal(err)
	}
	r := relay{policy: p, upstream: upstream, markIPv6: func(packet []byte) error {
		return markIPv6Ingress(packet, ready)
	}}
	go func() { log.Fatal(r.serveUDP(udp)) }()
	log.Fatal(r.serveTCP(tcp))
}
