//go:build !linux

package main

import "net"

func enableUDPPktInfo(*net.UDPConn) {}

func replyPktInfoOOB([]byte) []byte { return nil }
