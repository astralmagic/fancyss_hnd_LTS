package main

import (
	"bytes"
	"encoding/binary"
	"net"
	"strings"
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
	"reject\tregexp:^blocked[0-9]+\\.example$\n"

func TestPolicyDomainOrder(t *testing.T) {
	p, err := readPolicy(strings.NewReader(testPolicy))
	if err != nil {
		t.Fatal(err)
	}
	for name, want := range map[string]bool{
		"allow.media.example":         false,
		"other.allow.media.example":   true,
		"media.example":               true,
		"late.media.example":          true,
		"unrelated.example":           false,
		"nomedia.example":             false,
		"exact.example":               true,
		"sub.exact.example":           false,
		"has-blocked-keyword.example": true,
		"blocked42.example":           true,
		"blocked42.example.net":       false,
	} {
		t.Run(name, func(t *testing.T) {
			if got := p.rejects(name); got != want {
				t.Fatalf("rejects = %v, want %v", got, want)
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
	}{
		{"MEDIA.Example", 28, true},
		{"media.example", 1, false},
		{"allow.media.example", 28, false},
		{"sub.exact.example", 28, false},
		{"elsewhere.example", 28, false},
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

	r := relay{policy: p, upstream: upstreamTCP.Addr().String()}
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
				} else if !bytes.Equal(reply, upstreamAnswer(request, tc.qtype)) {
					t.Fatalf("upstream answer changed for %s type %d: %x", tc.name, tc.qtype, reply)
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
