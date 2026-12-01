// Package hello reads a TLS ClientHello off a connection just far enough to learn the SNI, with hard limits,
// and hands back every byte it consumed so the caller can replay them to the real TLS endpoint. It never
// terminates TLS and holds no key. Throwaway prototype of the R2 forwarder's front half.
package hello

import (
	"encoding/binary"
	"errors"
	"io"
	"net"
	"net/netip"
	"strings"
)

// Limits bound what an unauthenticated peer can make the forwarder buffer.
type Limits struct {
	MaxHandshake int // bytes of ClientHello handshake message accepted (header included)
	MaxRecords   int // records a ClientHello may be spread over
}

func DefaultLimits() Limits { return Limits{MaxHandshake: 16 << 10, MaxRecords: 4} }

// TLS alert descriptions the forwarder sends before closing (level fatal). Alert 0 means close silently.
const (
	AlertRecordOverflow    = 22
	AlertDecodeError       = 50
	AlertIllegalParameter  = 47
	AlertUnrecognizedName  = 112
	AlertUnexpectedMessage = 10
)

// Refusal is returned when the bytes are not an acceptable ClientHello.
type Refusal struct {
	Reason string
	Alert  byte
}

func (r *Refusal) Error() string { return "refused: " + r.Reason }

func refuse(reason string, alert byte) error { return &Refusal{reason, alert} }

type Info struct {
	SNI     string
	ALPN    []string
	ECH     bool // an encrypted_client_hello extension is present (real ECH and GREASE look alike on the outer hello)
	Records int
	Raw     []byte // every byte consumed, record headers included
}

// Read consumes records from c until one complete ClientHello is buffered. The caller owns the read deadline.
func Read(c net.Conn, lim Limits) (*Info, error) {
	var raw, hs []byte
	records := 0
	need := -1
	for {
		var h [5]byte
		if _, err := io.ReadFull(c, h[:]); err != nil {
			return nil, err
		}
		raw = append(raw, h[:]...)
		if h[0] != 0x16 {
			// Anything else (an HTTP request, an SSLv2 hello, noise) is not a TLS handshake record.
			return nil, refuse("not_tls", 0)
		}
		if h[1] != 3 || h[2] < 1 || h[2] > 3 {
			return nil, refuse("bad_record_version", 0)
		}
		n := int(binary.BigEndian.Uint16(h[3:]))
		if n == 0 || n > 16384 {
			return nil, refuse("record_oversized", AlertRecordOverflow)
		}
		records++
		if records > lim.MaxRecords {
			return nil, refuse("too_many_records", AlertDecodeError)
		}
		body := make([]byte, n)
		if _, err := io.ReadFull(c, body); err != nil {
			return nil, err
		}
		raw = append(raw, body...)
		hs = append(hs, body...)
		if need < 0 && len(hs) >= 4 {
			if hs[0] != 1 {
				return nil, refuse("not_client_hello", AlertUnexpectedMessage)
			}
			need = 4 + int(hs[1])<<16 + int(hs[2])<<8 + int(hs[3])
			if need > lim.MaxHandshake {
				return nil, refuse("hello_oversized", AlertDecodeError)
			}
		}
		if need >= 0 && len(hs) >= need {
			if len(hs) > need {
				return nil, refuse("trailing_bytes", AlertDecodeError)
			}
			break
		}
	}
	info, err := parse(hs[4:])
	if err != nil {
		return nil, err
	}
	info.Records, info.Raw = records, raw
	return info, nil
}

type cursor struct {
	b   []byte
	err error
}

func (c *cursor) take(n int) []byte {
	if c.err != nil || n < 0 || n > len(c.b) {
		c.err = errors.New("short")
		return nil
	}
	r := c.b[:n]
	c.b = c.b[n:]
	return r
}
func (c *cursor) u8() int {
	if b := c.take(1); b != nil {
		return int(b[0])
	}
	return 0
}
func (c *cursor) u16() int {
	if b := c.take(2); b != nil {
		return int(binary.BigEndian.Uint16(b))
	}
	return 0
}

func parse(b []byte) (*Info, error) {
	bad := func() (*Info, error) { return nil, refuse("malformed_client_hello", AlertDecodeError) }
	c := &cursor{b: b}
	c.take(2 + 32)
	c.take(c.u8())        // session id
	cs := c.take(c.u16()) // cipher suites
	if c.err != nil || len(cs) < 2 || len(cs)%2 != 0 {
		return bad()
	}
	c.take(c.u8()) // compression
	extLen := c.u16()
	ext := c.take(extLen)
	if c.err != nil || len(c.b) != 0 {
		return bad()
	}
	info := &Info{}
	seen := map[int]bool{}
	e := &cursor{b: ext}
	sniSeen := false
	for len(e.b) > 0 {
		t := e.u16()
		d := e.take(e.u16())
		if e.err != nil {
			return bad()
		}
		if seen[t] {
			return bad() // RFC 8446 4.2: at most one extension of each type
		}
		seen[t] = true
		switch t {
		case 0:
			sniSeen = true
			l := &cursor{b: d}
			list := &cursor{b: l.take(l.u16())}
			if l.err != nil || len(l.b) != 0 {
				return bad()
			}
			hosts := 0
			for len(list.b) > 0 {
				nt := list.u8()
				nm := list.take(list.u16())
				if list.err != nil {
					return bad()
				}
				if nt == 0 {
					hosts++
					name, ok := cleanName(string(nm))
					if !ok {
						return nil, refuse("bad_sni", AlertUnrecognizedName)
					}
					info.SNI = name
				}
			}
			if hosts != 1 {
				return bad()
			}
		case 16:
			l := &cursor{b: d}
			list := &cursor{b: l.take(l.u16())}
			for len(list.b) > 0 {
				info.ALPN = append(info.ALPN, string(list.take(list.u8())))
			}
			if l.err != nil || list.err != nil {
				return bad()
			}
		case 0xfe0d:
			info.ECH = true
		}
	}
	if !sniSeen || info.SNI == "" {
		return nil, refuse("no_sni", AlertUnrecognizedName)
	}
	return info, nil
}

// cleanName lower cases and validates a host_name: LDH labels, no IP literal, no trailing dot, at most 253 bytes.
func cleanName(s string) (string, bool) {
	if len(s) == 0 || len(s) > 253 || strings.HasSuffix(s, ".") {
		return "", false
	}
	s = strings.ToLower(s)
	if _, err := netip.ParseAddr(s); err == nil {
		return "", false
	}
	for _, label := range strings.Split(s, ".") {
		if len(label) == 0 || len(label) > 63 {
			return "", false
		}
		for _, ch := range label {
			if !(ch >= 'a' && ch <= 'z' || ch >= '0' && ch <= '9' || ch == '-' || ch == '_') {
				return "", false
			}
		}
	}
	return s, true
}

// Alert is the 7 byte TLS record for a fatal alert.
func Alert(desc byte) []byte { return []byte{0x15, 3, 3, 0, 2, 2, desc} }
