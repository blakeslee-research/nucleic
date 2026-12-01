// edge is the G0 prototype of `hydrangead edge`: an SNI only TLS passthrough forwarder. It accepts TCP on
// the public port, reads the ClientHello far enough to get the SNI (never terminating TLS, never holding a
// key), and relays the raw bytes over a Noise tunnel that the gateway dialled out to it.
package main

import (
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"os/signal"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/flynn/noise"

	"gatewayg0/hello"
	"gatewayg0/tunnel"
)

type multi []string

func (m *multi) String() string     { return strings.Join(*m, ",") }
func (m *multi) Set(s string) error { *m = append(*m, s); return nil }

var (
	listen      = flag.String("listen", ":443", "public TLS port")
	tunListen   = flag.String("tunnel-listen", ":7443", "port the gateway dials out to")
	keyPath     = flag.String("key", "", "forwarder static key file (see -keygen)")
	keygen      = flag.String("keygen", "", "write a new static key to this path, print the public key, exit")
	helloTO     = flag.Duration("hello-timeout", 5*time.Second, "whole ClientHello must arrive within this")
	maxHello    = flag.Int("max-hello", 16<<10, "largest ClientHello accepted, bytes")
	maxRecords  = flag.Int("max-records", 4, "most records a ClientHello may span")
	rate        = flag.Float64("rate", 20, "new connections per second per source address")
	burst       = flag.Float64("burst", 40, "burst per source address")
	perIP       = flag.Int("per-ip", 256, "concurrent connections per source address")
	maxPending  = flag.Int("max-pending", 4096, "connections that have not yet sent a full ClientHello")
	linger      = flag.Duration("linger", 30*time.Second, "after one direction ends, wait this long for the other")
	tapDir      = flag.String("tap", "", "debug: write the relayed bytes of each connection into this directory")
	statsEvery  = flag.Duration("stats", 0, "print a stats line this often")
	verbose     = flag.Bool("v", false, "log the outcome of every connection")
	pingEvery   = flag.Duration("ping", 5*time.Second, "tunnel keepalive interval")
	window      = flag.Uint("window", 256<<10, "per stream receive window")
	maxData     = flag.Int("max-data", 16<<10, "largest DATA frame")
	wanDelay    = flag.Duration("wan-delay", 0, "emulate this one way delay on the tunnel read side")
	allowedKeys multi
	snis        multi
)

type edge struct {
	key      noise.DHKey
	cur      atomic.Pointer[tunnel.Session]
	lim      *limiter
	pending  atomic.Int64
	mu       sync.Mutex
	counts   map[string]int64
	tunnels  atomic.Int64
	connSeq  atomic.Int64
	allowSNI map[string]bool
}

func main() {
	flag.Var(&allowedKeys, "authorized", "hex public key of a gateway allowed to open the tunnel (repeatable)")
	flag.Var(&snis, "sni", "SNI name to forward (repeatable); everything else is refused")
	flag.Parse()
	if *keygen != "" {
		pub, err := tunnel.GenerateKey(*keygen)
		if err != nil {
			log.Fatal(err)
		}
		fmt.Println(pub)
		return
	}
	k, err := tunnel.LoadKey(*keyPath)
	if err != nil {
		log.Fatal(err)
	}
	e := &edge{key: k, lim: newLimiter(*rate, *burst, *perIP), counts: map[string]int64{}, allowSNI: map[string]bool{}}
	for _, s := range snis {
		e.allowSNI[strings.ToLower(s)] = true
	}
	if *tapDir != "" {
		_ = os.MkdirAll(*tapDir, 0o755)
	}
	tl, err := net.Listen("tcp", *tunListen)
	if err != nil {
		log.Fatal(err)
	}
	pl, err := net.Listen("tcp", *listen)
	if err != nil {
		log.Fatal(err)
	}
	log.Printf("edge up: public %s tunnel %s snis %v", pl.Addr(), tl.Addr(), snis)
	go e.acceptTunnels(tl)
	if *statsEvery > 0 {
		go func() {
			for range time.Tick(*statsEvery) {
				e.printStats()
			}
		}()
	}
	sig := make(chan os.Signal, 4)
	signal.Notify(sig, syscall.SIGUSR1, syscall.SIGUSR2)
	go func() {
		for s := range sig {
			if s == syscall.SIGUSR1 {
				if t := e.cur.Load(); t != nil {
					log.Printf("SIGUSR1: dropping the tunnel")
					t.Close()
				}
			} else {
				e.printStats()
			}
		}
	}()
	for {
		c, err := pl.Accept()
		if err != nil {
			log.Fatal(err)
		}
		go e.handle(c.(*net.TCPConn))
	}
}

func (e *edge) count(k string) { e.mu.Lock(); e.counts[k]++; e.mu.Unlock() }

func (e *edge) printStats() {
	e.mu.Lock()
	cs := map[string]int64{}
	for k, v := range e.counts {
		cs[k] = v
	}
	e.mu.Unlock()
	st := map[string]any{"counts": cs, "goroutines": runtime.NumGoroutine(), "pending": e.pending.Load(), "tunnels_accepted": e.tunnels.Load()}
	if t := e.cur.Load(); t != nil {
		select {
		case <-t.Done():
			st["tunnel"] = "down"
		default:
			st["tunnel"], st["streams"], st["rtt_ms"] = "up", t.NumStreams(), t.RTT().Seconds()*1000
			st["tx_bytes"], st["rx_bytes"] = t.TxBytes.Load(), t.RxBytes.Load()
		}
	}
	b, _ := json.Marshal(st)
	log.Printf("stats %s", b)
}

func (e *edge) acceptTunnels(l net.Listener) {
	for {
		c, err := l.Accept()
		if err != nil {
			log.Fatal(err)
		}
		go func() {
			sec, err := tunnel.AcceptHandshake(c, e.key, func(pub []byte) bool {
				for _, a := range allowedKeys {
					if a == hex.EncodeToString(pub) {
						return true
					}
				}
				return false
			})
			if err != nil {
				e.count("tunnel_handshake_failed")
				log.Printf("tunnel from %s refused: %v", c.RemoteAddr(), err)
				c.Close()
				return
			}
			opt := tunnel.DefaultOptions()
			opt.Window, opt.MaxData, opt.PingInterval = uint32(*window), *maxData, *pingEvery
			if *wanDelay > 0 {
				opt.WrapConn = func(c net.Conn) net.Conn { return tunnel.DelayReads(c, *wanDelay) }
			}
			s, err := tunnel.NewSession(c, sec, opt)
			if err != nil {
				c.Close()
				return
			}
			// A gateway that reconnects replaces the old session even if this side has not noticed it died yet.
			if old := e.cur.Swap(s); old != nil {
				old.Close()
			}
			e.tunnels.Add(1)
			log.Printf("tunnel up from %s (key %x)", c.RemoteAddr(), sec2pub(s))
			<-s.Done()
			log.Printf("tunnel down: %v", s.Err())
		}()
	}
}

func (e *edge) handle(c *net.TCPConn) {
	defer c.Close()
	ap := c.RemoteAddr().(*net.TCPAddr).AddrPort()
	ip := ap.Addr().Unmap()
	if e.pending.Add(1) > int64(*maxPending) {
		e.pending.Add(-1)
		e.count("refused_max_pending")
		return
	}
	pendingHeld := true
	release := func() {
		if pendingHeld {
			pendingHeld = false
			e.pending.Add(-1)
		}
	}
	defer release()
	if !e.lim.acquire(ip) {
		e.count("refused_rate_limit")
		return
	}
	defer e.lim.release(ip)

	_ = c.SetReadDeadline(time.Now().Add(*helloTO))
	info, err := hello.Read(c, hello.Limits{MaxHandshake: *maxHello, MaxRecords: *maxRecords})
	if err != nil {
		reason := "read_error"
		if r, ok := err.(*hello.Refusal); ok {
			reason = r.Reason
			if r.Alert != 0 {
				_, _ = c.Write(hello.Alert(r.Alert))
			}
		} else if ne, ok := err.(net.Error); ok && ne.Timeout() {
			reason = "hello_timeout"
		} else if err == io.EOF || err == io.ErrUnexpectedEOF {
			reason = "closed_before_hello"
		}
		e.count("refused_" + reason)
		if *verbose {
			log.Printf("conn %s refused: %s (alert %v)", ap, reason, err)
		}
		return
	}
	_ = c.SetReadDeadline(time.Time{})
	release()
	if !e.allowSNI[info.SNI] {
		_, _ = c.Write(hello.Alert(hello.AlertUnrecognizedName))
		e.count("refused_unknown_sni")
		log.Printf("refused %s: unknown sni %q ech=%v", ap, info.SNI, info.ECH)
		return
	}
	sess := e.cur.Load()
	if sess == nil {
		e.count("refused_no_tunnel")
		return
	}
	st, err := sess.Open(info.SNI, ap, 443)
	if err != nil {
		e.count("refused_open_" + err.Error())
		return
	}
	e.count("forwarded")
	if *verbose {
		log.Printf("conn %s forwarded: sni=%s records=%d hello=%dB ech-ext=%v alpn=%v", ap, info.SNI, info.Records, len(info.Raw), info.ECH, info.ALPN)
	}
	var tap [2]*os.File
	if *tapDir != "" {
		id := e.connSeq.Add(1)
		for i, suffix := range []string{"c2g", "g2c"} {
			tap[i], _ = os.Create(fmt.Sprintf("%s/%05d-%s.%s", *tapDir, id, info.SNI, suffix))
		}
		defer func() {
			for _, f := range tap {
				if f != nil {
					f.Close()
				}
			}
		}()
	}
	splice(c, st, info.Raw, tap, *linger)
}

func sec2pub(s *tunnel.Session) []byte { return s.PeerKey()[:4] }

// splice relays both directions. The buffered ClientHello goes first. A half close on one side becomes a FIN on
// the other; an abort on either side becomes an abort on the other; after one direction ends the other gets a
// bounded linger so a client that never closes cannot pin a stream forever.
func splice(c *net.TCPConn, st *tunnel.Stream, first []byte, tap [2]*os.File, linger time.Duration) {
	var c2g io.Writer = st
	var g2c io.Writer = c
	if tap[0] != nil {
		c2g = io.MultiWriter(st, tap[0])
		g2c = io.MultiWriter(c, tap[1])
	}
	if _, err := c2g.Write(first); err != nil {
		st.Abort()
		return
	}
	done := make(chan struct{}, 2)
	go func() { // client to gateway
		_, err := io.Copy(c2g, c)
		if err != nil {
			st.Abort()
		} else {
			_ = st.CloseWrite()
		}
		done <- struct{}{}
	}()
	go func() { // gateway to client
		_, err := io.Copy(g2c, st)
		if err != nil {
			_ = c.SetLinger(0) // reset the client rather than a clean FIN: the TLS session did not end cleanly
			c.Close()
		} else {
			_ = c.CloseWrite()
		}
		done <- struct{}{}
	}()
	<-done
	t := time.NewTimer(linger)
	defer t.Stop()
	select {
	case <-done:
	case <-t.C:
	}
	st.Close()
}

// ---- per source limiter ----

type bucket struct {
	tokens float64
	last   time.Time
	conns  int
}

type limiter struct {
	mu          sync.Mutex
	m           map[netip.Addr]*bucket
	rate, burst float64
	perIP       int
}

func newLimiter(rate, burst float64, perIP int) *limiter {
	return &limiter{m: map[netip.Addr]*bucket{}, rate: rate, burst: burst, perIP: perIP}
}

func (l *limiter) acquire(ip netip.Addr) bool {
	l.mu.Lock()
	defer l.mu.Unlock()
	now := time.Now()
	b := l.m[ip]
	if b == nil {
		if len(l.m) > 100000 { // bound the table: drop idle entries
			for k, v := range l.m {
				if v.conns == 0 && now.Sub(v.last) > time.Minute {
					delete(l.m, k)
				}
			}
		}
		b = &bucket{tokens: l.burst, last: now}
		l.m[ip] = b
	}
	b.tokens = min(l.burst, b.tokens+now.Sub(b.last).Seconds()*l.rate)
	b.last = now
	if b.tokens < 1 || b.conns >= l.perIP {
		return false
	}
	b.tokens--
	b.conns++
	return true
}

func (l *limiter) release(ip netip.Addr) {
	l.mu.Lock()
	if b := l.m[ip]; b != nil {
		b.conns--
	}
	l.mu.Unlock()
}
