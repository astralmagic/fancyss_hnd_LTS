//go:build linux

package main

import (
	"bytes"
	"net"
	"syscall"
	"testing"
)

func TestReplyPktInfoOOB(t *testing.T) {
	var v4 [12]byte
	v4[0] = 7 // ipi_ifindex
	copy(v4[4:8], net.IPv4(192, 168, 50, 1).To4())
	copy(v4[8:12], net.IPv4(192, 168, 50, 1).To4())
	v4OOB := replyPktInfoOOB(buildCmsg(syscall.SOL_IP, syscall.IP_PKTINFO, v4[:]))
	msgs, err := syscall.ParseSocketControlMessage(v4OOB)
	if err != nil || len(msgs) != 1 {
		t.Fatalf("unexpected v4 cmsg: %v, err=%v", msgs, err)
	}
	if !bytes.Equal(msgs[0].Data[:4], []byte{0, 0, 0, 0}) || !bytes.Equal(msgs[0].Data[4:8], v4[4:8]) {
		t.Fatalf("unexpected v4 pktinfo data: %x", msgs[0].Data)
	}

	var v6Global [20]byte
	copy(v6Global[:16], net.ParseIP("2001:db8::1").To16())
	v6Global[16] = 5
	v6GlobalOOB := replyPktInfoOOB(buildCmsg(syscall.SOL_IPV6, syscall.IPV6_PKTINFO, v6Global[:]))
	msgs, err = syscall.ParseSocketControlMessage(v6GlobalOOB)
	if err != nil || len(msgs) != 1 {
		t.Fatalf("unexpected v6 global cmsg: %v, err=%v", msgs, err)
	}
	if !bytes.Equal(msgs[0].Data[:16], v6Global[:16]) || !bytes.Equal(msgs[0].Data[16:20], []byte{0, 0, 0, 0}) {
		t.Fatalf("unexpected v6 global pktinfo data: %x", msgs[0].Data)
	}

	var v6LL [20]byte
	copy(v6LL[:16], net.ParseIP("fe80::1").To16())
	v6LL[16] = 9
	v6LLOOB := replyPktInfoOOB(buildCmsg(syscall.SOL_IPV6, syscall.IPV6_PKTINFO, v6LL[:]))
	msgs, err = syscall.ParseSocketControlMessage(v6LLOOB)
	if err != nil || len(msgs) != 1 {
		t.Fatalf("unexpected v6 link-local cmsg: %v, err=%v", msgs, err)
	}
	if !bytes.Equal(msgs[0].Data[:20], v6LL[:20]) {
		t.Fatalf("expected link-local ifindex preserved, got %x", msgs[0].Data)
	}
}
