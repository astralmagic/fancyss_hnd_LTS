//go:build linux

package main

import (
	"net"
	"syscall"
	"unsafe"
)

func enableUDPPktInfo(conn *net.UDPConn) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return
	}
	_ = raw.Control(func(fd uintptr) {
		_ = syscall.SetsockoptInt(int(fd), syscall.SOL_IP, syscall.IP_PKTINFO, 1)
		_ = syscall.SetsockoptInt(int(fd), syscall.SOL_IPV6, syscall.IPV6_RECVPKTINFO, 1)
	})
}

func replyPktInfoOOB(oob []byte) []byte {
	msgs, err := syscall.ParseSocketControlMessage(oob)
	if err != nil {
		return nil
	}
	for _, msg := range msgs {
		switch {
		case msg.Header.Level == syscall.SOL_IP && msg.Header.Type == syscall.IP_PKTINFO && len(msg.Data) >= 12:
			var data [12]byte
			copy(data[4:8], msg.Data[4:8]) // ipi_spec_dst; keep ipi_ifindex=0 for routing lookup
			return buildCmsg(syscall.SOL_IP, syscall.IP_PKTINFO, data[:])
		case msg.Header.Level == syscall.SOL_IPV6 && msg.Header.Type == syscall.IPV6_PKTINFO && len(msg.Data) >= 20:
			var data [20]byte
			copy(data[:16], msg.Data[:16]) // ipi6_addr
			if net.IP(data[:16]).IsLinkLocalUnicast() {
				copy(data[16:20], msg.Data[16:20]) // ipi6_ifindex required for link-local
			}
			return buildCmsg(syscall.SOL_IPV6, syscall.IPV6_PKTINFO, data[:])
		}
	}
	return nil
}

func buildCmsg(level, typ int32, data []byte) []byte {
	buf := make([]byte, syscall.CmsgSpace(len(data)))
	hdr := (*syscall.Cmsghdr)(unsafe.Pointer(&buf[0]))
	hdr.Level = level
	hdr.Type = typ
	hdr.SetLen(syscall.CmsgLen(len(data)))
	copy(buf[syscall.CmsgLen(0):], data)
	return buf
}
