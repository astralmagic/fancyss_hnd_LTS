package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

func query(name string, qtype uint16) []byte {
	packet := make([]byte, 12)
	packet[0], packet[1], packet[2], packet[5] = 0x34, 0x56, 1, 1
	for _, label := range strings.Split(name, ".") {
		packet = append(packet, byte(len(label)))
		packet = append(packet, label...)
	}
	return append(packet, 0, byte(qtype>>8), byte(qtype), 0, 1)
}

const testPolicy = "pass\tfull:allow.media.example\n" +
	"reject\tdomain:media.example\n" +
	"pass\tdomain:late.media.example\n" +
	"reject\tfull:exact.example\n" +
	"reject\tkeyword:blocked-keyword\n" +
	"reject\tregexp:^blocked[0-9]+\\.example$\n" +
	"force\tdomain:forced.example\n" +
	"force\tfull:late.media.example\n" +
	"force\tfull:allow.media.example\n" +
	"force\tfull:failed.example\n"

func TestPolicyDomainOrder(t *testing.T) {
	p, err := readPolicy(strings.NewReader(testPolicy))
	if err != nil {
		t.Fatal(err)
	}
	for name, want := range map[string]string{
		"allow.media.example":         "pass",
		"other.allow.media.example":   "reject",
		"media.example":               "reject",
		"late.media.example":          "reject",
		"unrelated.example":           "",
		"nomedia.example":             "",
		"exact.example":               "reject",
		"sub.exact.example":           "",
		"has-blocked-keyword.example": "reject",
		"blocked42.example":           "reject",
		"blocked42.example.net":       "",
		"sub.forced.example":          "force",
	} {
		t.Run(name, func(t *testing.T) {
			if got := p.action(name); got != want {
				t.Fatalf("action = %q, want %q", got, want)
			}
		})
	}
}

func TestRelayKeepsAAndUnmatchedAAAA(t *testing.T) {
	p, err := readPolicy(strings.NewReader(testPolicy))
	if err != nil {
		t.Fatal(err)
	}
	upstreamTCP, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer upstreamTCP.Close()
	upstreamUDP, err := net.ListenPacket("udp4", upstreamTCP.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer upstreamUDP.Close()

	cases := []struct {
		name  string
		qtype uint16
		block bool
		mark  bool
	}{
		{"MEDIA.Example", 28, true, false},
		{"media.example", 1, false, false},
		{"allow.media.example", 28, false, false},
		{"sub.exact.example", 28, false, false},
		{"elsewhere.example", 28, false, false},
		{"forced.example", 1, false, false},
		{"forced.example", 28, false, true},
		{"failed.example", 28, false, true},
	}

	go func() {
		for _, tc := range cases {
			if tc.block {
				continue
			}
			conn, err := upstreamTCP.Accept()
			if err != nil {
				return
			}
			request, err := readTCP(conn)
			if err == nil {
				_ = writeTCP(conn, upstreamAnswer(request, tc.qtype))
			}
			conn.Close()
		}
	}()
	go func() {
		for _, tc := range cases {
			if tc.block {
				continue
			}
			var buf [512]byte
			n, client, err := upstreamUDP.ReadFrom(buf[:])
			if err != nil {
				return
			}
			_, _ = upstreamUDP.WriteTo(upstreamAnswer(buf[:n], tc.qtype), client)
		}
	}()

	var marksMu sync.Mutex
	var marks []string
	r := relay{policy: p, upstream: upstreamTCP.Addr().String(), markIPv6: func(packet []byte) error {
		commands, err := ipv6AnswerIPSetCommands(packet)
		if err != nil {
			return err
		}
		marksMu.Lock()
		marks = append(marks, commands)
		marksMu.Unlock()
		if bytes.HasPrefix(packet[12:], []byte("\x06failed")) {
			return errors.New("ipset unavailable")
		}
		return nil
	}}
	frontTCP, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer frontTCP.Close()
	frontUDP, err := net.ListenPacket("udp4", frontTCP.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer frontUDP.Close()
	go r.serveTCP(frontTCP)
	go r.serveUDP(frontUDP)

	for _, network := range []string{"udp", "tcp"} {
		t.Run(network, func(t *testing.T) {
			for _, tc := range cases {
				request := query(tc.name, tc.qtype)
				reply, err := exchange(network, frontTCP.Addr().String(), request)
				if err != nil {
					t.Fatal(err)
				}
				if tc.block {
					if len(reply) != len(request) || reply[3] != 0x80 ||
						binary.BigEndian.Uint16(reply[6:8]) != 0 ||
						!bytes.Equal(reply[12:], request[12:]) {
						t.Fatalf("expected AAAA NODATA for %s, got %x", tc.name, reply)
					}
				} else if tc.name == "failed.example" {
					if !bytes.Equal(reply, responseHeader(request, 2, len(request))) {
						t.Fatalf("expected SERVFAIL on ipset failure, got %x", reply)
					}
				} else if !bytes.Equal(reply, upstreamAnswer(request, tc.qtype)) {
					t.Fatalf("upstream answer changed for %s type %d: %x", tc.name, tc.qtype, reply)
				}
				marksMu.Lock()
				got := append([]string(nil), marks...)
				marks = nil
				marksMu.Unlock()
				if tc.mark {
					if len(got) != 1 || got[0] != "add fss_shunt_dns_net6 2001:db8::1 timeout 300\n" {
						t.Fatalf("unexpected ingress commands for %s: %q", tc.name, got)
					}
				} else if len(got) > 0 {
					t.Fatalf("unexpected ingress mark for %s type %d: %q", tc.name, tc.qtype, got)
				}
			}
		})
	}
}

func upstreamAnswer(request []byte, qtype uint16) []byte {
	packet := append([]byte(nil), request...)
	packet[2], packet[3], packet[7] = 0x81, 0x80, 1
	packet = append(packet, 0xc0, 12, byte(qtype>>8), byte(qtype), 0, 1, 0, 0, 0, 60)
	if qtype == 1 {
		return append(packet, 0, 4, 192, 0, 2, 1)
	}
	return append(packet, 0, 16, 0x20, 1, 0xd, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1)
}

func TestForcedAnswerWaitsForFirewall(t *testing.T) {
	ready := filepath.Join(t.TempDir(), "firewall-ready")
	reply := upstreamAnswer(query("forced.example", 28), 28)
	if err := markIPv6Ingress(reply, ready); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("mark before firewall should fail, got %v", err)
	}
	if err := markIPv6Ingress(upstreamAnswer(query("forced.example", 1), 1), ready); err != nil {
		t.Fatalf("response without IPv6 addresses should pass, got %v", err)
	}
}

func TestIngressTimeoutKeepsShortAnswersRoutable(t *testing.T) {
	request := query("forced.example", 28)
	for _, test := range []struct {
		name string
		ttl  uint32
		want string
	}{
		{"zero TTL", 0, "300"},
		{"SmartDNS stale reply", 3, "300"},
		{"regular TTL", 900, "900"},
		{"ipset timeout limit", ^uint32(0), "2147483"},
	} {
		t.Run(test.name, func(t *testing.T) {
			reply := upstreamAnswer(request, 28)
			ttl := reply[len(request)+6 : len(request)+10]
			binary.BigEndian.PutUint32(ttl, test.ttl)
			commands, err := ipv6AnswerIPSetCommands(reply)
			if want := "add fss_shunt_dns_net6 2001:db8::1 timeout " + test.want + "\n"; err != nil || commands != want {
				t.Fatalf("ingress commands = %q, err = %v, want %q", commands, err, want)
			}
			if got := binary.BigEndian.Uint32(ttl); got != test.ttl {
				t.Fatalf("DNS TTL changed from %d to %d", test.ttl, got)
			}
		})
	}
}
