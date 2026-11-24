package tunnel

import (
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"sync"
	"sync/atomic"
	"time"
)

// Frame types. Every frame is one Noise transport message: type u8, stream u32 (big endian), payload.
// The Noise message limit (65535 including the 16 byte tag) bounds a frame at 65514 payload bytes.
const (
	FHello  = 1 // both ways, first frame: version u8, maxData u16, window u32, maxStreams u16, pingMs u32
	FOpen   = 2 // forwarder to gateway: version u8, sniLen u8, sni, family u8 (4|6), ip, port u16, dstPort u16
	FData   = 3 // either way: stream bytes (never more than the receiver's advertised window outstanding)
	FWindow = 4 // either way: u32 credit returned for one stream
	FFin    = 5 // either way: half close, the sender writes no more
	FRst    = 6 // either way: u8 code, abort one stream
	FPing   = 7 // either way: 8 opaque bytes, answered by FPong carrying the same bytes
	FPong   = 8
	FGoAway = 9 // forwarder to gateway: no new streams will be opened (graceful drain)

	headerLen   = 5
	maxFramePay = 65535 - 16 - headerLen
)

// Reset codes carried in FRst.
const (
	RstRefused  = 1 // no capacity or not accepted
	RstProtocol = 2 // flow control or framing violation
	RstAbort    = 3 // the local application aborted
	RstNoStream = 4 // data for a stream the receiver does not know
)

var (
	ErrReset      = errors.New("tunnel: stream reset by peer")
	ErrTunnelDown = errors.New("tunnel: session closed")
	ErrRefused    = errors.New("tunnel: stream refused")
)

// Options are the per session limits each side advertises in FHello.
type Options struct {
	Window       uint32        // per stream receive window in bytes (the peer's send credit)
	MaxData      int           // largest DATA payload this side sends
	MaxStreams   int           // concurrent streams this side will accept
	PingInterval time.Duration // keepalive period; the peer is declared dead after 3 missed intervals of silence
	WriteTimeout time.Duration
	WrapConn     func(net.Conn) net.Conn // optional, applied after the handshake (WAN delay emulation in tests)
}

func DefaultOptions() Options {
	return Options{Window: 256 << 10, MaxData: 16 << 10, MaxStreams: 4096, PingInterval: 5 * time.Second, WriteTimeout: 15 * time.Second}
}

type Session struct {
	conn net.Conn
	sec  *secure
	opt  Options
	peer struct {
		window     uint32
		maxData    int
		maxStreams int
	}

	wmu sync.Mutex // serialises Encrypt+write: Noise nonces are sequential

	mu      sync.Mutex
	streams map[uint32]*Stream
	nextID  uint32
	goaway  bool
	err     error

	accept chan *Stream
	done   chan struct{}

	lastRecv atomic.Int64 // unix nanos of the last frame received
	rttNanos atomic.Int64
	TxBytes  atomic.Int64
	RxBytes  atomic.Int64
	Opened   atomic.Int64
}

// NewSession exchanges FHello with the peer, then starts the read and keepalive loops.
func NewSession(c net.Conn, sec *secure, opt Options) (*Session, error) {
	if opt.WrapConn != nil {
		c = opt.WrapConn(c)
	}
	s := &Session{conn: c, sec: sec, opt: opt, streams: map[uint32]*Stream{}, nextID: 1,
		accept: make(chan *Stream, 256), done: make(chan struct{})}
	hello := make([]byte, 13)
	hello[0] = 1
	binary.BigEndian.PutUint16(hello[1:], uint16(opt.MaxData))
	binary.BigEndian.PutUint32(hello[3:], opt.Window)
	binary.BigEndian.PutUint16(hello[7:], uint16(opt.MaxStreams))
	binary.BigEndian.PutUint32(hello[9:], uint32(opt.PingInterval/time.Millisecond))
	if err := s.send(FHello, 0, hello); err != nil {
		return nil, err
	}
	_ = c.SetReadDeadline(time.Now().Add(10 * time.Second))
	t, _, p, err := s.readFrame()
	_ = c.SetReadDeadline(time.Time{})
	if err != nil || t != FHello || len(p) != 13 || p[0] != 1 {
		c.Close()
		return nil, fmt.Errorf("tunnel: bad hello (%v)", err)
	}
	s.peer.maxData = int(binary.BigEndian.Uint16(p[1:]))
	s.peer.window = binary.BigEndian.Uint32(p[3:])
	s.peer.maxStreams = int(binary.BigEndian.Uint16(p[7:]))
	s.lastRecv.Store(time.Now().UnixNano())
	go s.readLoop()
	go s.keepalive()
	return s, nil
}

func (s *Session) Done() <-chan struct{} { return s.done }
func (s *Session) Err() error            { s.mu.Lock(); defer s.mu.Unlock(); return s.err }
func (s *Session) NumStreams() int       { s.mu.Lock(); defer s.mu.Unlock(); return len(s.streams) }
func (s *Session) RTT() time.Duration    { return time.Duration(s.rttNanos.Load()) }
func (s *Session) PeerKey() []byte       { return s.sec.peer }

func (s *Session) Close() { s.fail(ErrTunnelDown) }

func (s *Session) fail(err error) {
	s.mu.Lock()
	if s.err != nil {
		s.mu.Unlock()
		return
	}
	s.err = err
	st := s.streams
	s.streams = map[uint32]*Stream{}
	close(s.done)
	s.mu.Unlock()
	s.conn.Close()
	for _, x := range st {
		x.terminate(fmt.Errorf("%w: %v", ErrTunnelDown, err))
	}
}

func (s *Session) send(t byte, id uint32, payload []byte) error {
	buf := make([]byte, headerLen+len(payload))
	buf[0] = t
	binary.BigEndian.PutUint32(buf[1:], id)
	copy(buf[headerLen:], payload)
	s.wmu.Lock()
	defer s.wmu.Unlock()
	ct, err := s.sec.send.Encrypt(nil, nil, buf)
	if err != nil {
		return err
	}
	_ = s.conn.SetWriteDeadline(time.Now().Add(s.opt.WriteTimeout))
	if err := writeRecord(s.conn, ct); err != nil {
		go s.fail(err)
		return err
	}
	s.TxBytes.Add(int64(len(ct) + 2))
	return nil
}

func (s *Session) readFrame() (byte, uint32, []byte, error) {
	ct, err := readRecord(s.conn)
	if err != nil {
		return 0, 0, nil, err
	}
	s.RxBytes.Add(int64(len(ct) + 2))
	pt, err := s.sec.recv.Decrypt(nil, nil, ct)
	if err != nil {
		return 0, 0, nil, err
	}
	if len(pt) < headerLen {
		return 0, 0, nil, errors.New("short frame")
	}
	return pt[0], binary.BigEndian.Uint32(pt[1:]), pt[headerLen:], nil
}

func (s *Session) keepalive() {
	if s.opt.PingInterval <= 0 {
		return
	}
	tk := time.NewTicker(s.opt.PingInterval)
	defer tk.Stop()
	for {
		select {
		case <-s.done:
			return
		case <-tk.C:
			if time.Since(time.Unix(0, s.lastRecv.Load())) > 3*s.opt.PingInterval {
				s.fail(errors.New("keepalive timeout"))
				return
			}
			var p [8]byte
			binary.BigEndian.PutUint64(p[:], uint64(time.Now().UnixNano()))
			go s.send(FPing, 0, p[:])
		}
	}
}

func (s *Session) get(id uint32) *Stream { s.mu.Lock(); defer s.mu.Unlock(); return s.streams[id] }
func (s *Session) remove(id uint32)      { s.mu.Lock(); delete(s.streams, id); s.mu.Unlock() }

func (s *Session) readLoop() {
	for {
		t, id, p, err := s.readFrame()
		if err != nil {
			s.fail(err)
			return
		}
		s.lastRecv.Store(time.Now().UnixNano())
		switch t {
		case FOpen:
			s.onOpen(id, p)
		case FData:
			if st := s.get(id); st != nil {
				st.onData(p)
			} else {
				go s.send(FRst, id, []byte{RstNoStream})
			}
		case FWindow:
			if st := s.get(id); st != nil && len(p) == 4 {
				st.onWindow(binary.BigEndian.Uint32(p))
			}
		case FFin:
			if st := s.get(id); st != nil {
				st.onFin()
			}
		case FRst:
			if st := s.get(id); st != nil {
				st.terminate(ErrReset)
				s.remove(id)
			}
		case FPing:
			go s.send(FPong, 0, append([]byte(nil), p...))
		case FPong:
			if len(p) == 8 {
				s.rttNanos.Store(time.Now().UnixNano() - int64(binary.BigEndian.Uint64(p)))
			}
		case FGoAway:
			s.mu.Lock()
			s.goaway = true
			s.mu.Unlock()
		default:
			s.fail(fmt.Errorf("unknown frame type %d", t))
			return
		}
	}
}

func (s *Session) onOpen(id uint32, p []byte) {
	st, err := parseOpen(s, id, p)
	if err != nil {
		go s.send(FRst, id, []byte{RstProtocol})
		return
	}
	s.mu.Lock()
	if len(s.streams) >= s.opt.MaxStreams || s.streams[id] != nil {
		s.mu.Unlock()
		go s.send(FRst, id, []byte{RstRefused})
		return
	}
	s.streams[id] = st
	s.mu.Unlock()
	select {
	case s.accept <- st:
	default:
		s.remove(id)
		go s.send(FRst, id, []byte{RstRefused})
	}
}

// Accept returns the next stream the peer opened (gateway side).
func (s *Session) Accept() (*Stream, error) {
	select {
	case st := <-s.accept:
		return st, nil
	case <-s.done:
		return nil, s.Err()
	}
}

// Open starts a stream towards the peer (forwarder side), carrying the SNI and the client's address in the open frame.
func (s *Session) Open(sni string, client netip.AddrPort, dstPort uint16) (*Stream, error) {
	s.mu.Lock()
	if s.err != nil || s.goaway {
		s.mu.Unlock()
		return nil, ErrTunnelDown
	}
	if len(s.streams) >= s.peer.maxStreams {
		s.mu.Unlock()
		return nil, ErrRefused
	}
	id := s.nextID
	s.nextID += 2
	st := newStream(s, id)
	st.credit = int(s.peer.window)
	st.SNI, st.Client, st.DstPort = sni, client, dstPort
	s.streams[id] = st
	s.mu.Unlock()
	ip := client.Addr().Unmap()
	b := []byte{1, byte(len(sni))}
	b = append(b, sni...)
	if ip.Is4() {
		a := ip.As4()
		b = append(b, 4)
		b = append(b, a[:]...)
	} else {
		a := ip.As16()
		b = append(b, 6)
		b = append(b, a[:]...)
	}
	b = binary.BigEndian.AppendUint16(b, client.Port())
	b = binary.BigEndian.AppendUint16(b, dstPort)
	if err := s.send(FOpen, id, b); err != nil {
		s.remove(id)
		return nil, err
	}
	s.Opened.Add(1)
	return st, nil
}

func parseOpen(s *Session, id uint32, p []byte) (*Stream, error) {
	if len(p) < 2 || p[0] != 1 {
		return nil, errors.New("bad open")
	}
	n := int(p[1])
	if len(p) < 2+n+1 {
		return nil, errors.New("bad open")
	}
	sni := string(p[2 : 2+n])
	rest := p[2+n:]
	al := 4
	if rest[0] == 6 {
		al = 16
	} else if rest[0] != 4 {
		return nil, errors.New("bad family")
	}
	if len(rest) != 1+al+4 {
		return nil, errors.New("bad open length")
	}
	ip, _ := netip.AddrFromSlice(rest[1 : 1+al])
	st := newStream(s, id)
	st.credit = int(s.peer.window)
	st.SNI = sni
	st.Client = netip.AddrPortFrom(ip, binary.BigEndian.Uint16(rest[1+al:]))
	st.DstPort = binary.BigEndian.Uint16(rest[1+al+2:])
	return st, nil
}

// ---- stream ----

type Stream struct {
	s  *Session
	id uint32

	SNI     string
	Client  netip.AddrPort
	DstPort uint16

	mu          sync.Mutex
	rq          [][]byte
	rqBytes     int
	consumed    uint32
	rfin        bool
	rerr        error
	credit      int
	wfin        bool
	werr        error
	closedLocal bool

	readCh, writeCh chan struct{}
	rd, wd          deadline
}

func newStream(s *Session, id uint32) *Stream {
	return &Stream{s: s, id: id, readCh: make(chan struct{}, 1), writeCh: make(chan struct{}, 1), rd: makeDeadline(), wd: makeDeadline()}
}

func poke(c chan struct{}) {
	select {
	case c <- struct{}{}:
	default:
	}
}

func (st *Stream) terminate(err error) {
	st.mu.Lock()
	if st.rerr == nil {
		st.rerr = err
	}
	if st.werr == nil {
		st.werr = err
	}
	st.rq, st.rqBytes = nil, 0
	st.mu.Unlock()
	poke(st.readCh)
	poke(st.writeCh)
}

func (st *Stream) onData(p []byte) {
	st.mu.Lock()
	if st.closedLocal || st.rerr != nil {
		st.mu.Unlock()
		st.abort(RstAbort)
		return
	}
	if uint32(st.rqBytes+len(p)) > st.s.opt.Window {
		st.mu.Unlock()
		st.abort(RstProtocol)
		return
	}
	st.rq = append(st.rq, append([]byte(nil), p...))
	st.rqBytes += len(p)
	st.mu.Unlock()
	poke(st.readCh)
}

func (st *Stream) onWindow(n uint32) {
	st.mu.Lock()
	st.credit += int(n)
	st.mu.Unlock()
	poke(st.writeCh)
}

func (st *Stream) onFin() {
	st.mu.Lock()
	st.rfin = true
	gone := st.closedLocal
	st.mu.Unlock()
	poke(st.readCh)
	if gone {
		st.s.remove(st.id)
	}
}

func (st *Stream) abort(code byte) {
	st.terminate(ErrReset)
	st.s.remove(st.id)
	go st.s.send(FRst, st.id, []byte{code})
}

// Abort resets the stream: the peer sees ErrReset and any unread data is dropped.
func (st *Stream) Abort() { st.abort(RstAbort) }

func (st *Stream) Read(p []byte) (int, error) {
	for {
		st.mu.Lock()
		if st.rerr != nil {
			err := st.rerr
			st.mu.Unlock()
			return 0, err
		}
		if len(st.rq) > 0 {
			n := copy(p, st.rq[0])
			st.rq[0] = st.rq[0][n:]
			if len(st.rq[0]) == 0 {
				st.rq = st.rq[1:]
			}
			st.rqBytes -= n
			st.consumed += uint32(n)
			var give uint32
			if st.consumed >= st.s.opt.Window/2 {
				give, st.consumed = st.consumed, 0
			}
			st.mu.Unlock()
			if give > 0 {
				var b [4]byte
				binary.BigEndian.PutUint32(b[:], give)
				_ = st.s.send(FWindow, st.id, b[:])
			}
			return n, nil
		}
		if st.rfin {
			st.mu.Unlock()
			return 0, io.EOF
		}
		st.mu.Unlock()
		select {
		case <-st.readCh:
		case <-st.rd.wait():
			return 0, os.ErrDeadlineExceeded
		case <-st.s.done:
			return 0, ErrTunnelDown
		}
	}
}

func (st *Stream) Write(p []byte) (int, error) {
	total := 0
	for len(p) > 0 {
		st.mu.Lock()
		if st.werr != nil || st.wfin || st.closedLocal {
			err := st.werr
			if err == nil {
				err = io.ErrClosedPipe
			}
			st.mu.Unlock()
			return total, err
		}
		if st.credit <= 0 {
			st.mu.Unlock()
			select {
			case <-st.writeCh:
			case <-st.wd.wait():
				return total, os.ErrDeadlineExceeded
			case <-st.s.done:
				return total, ErrTunnelDown
			}
			continue
		}
		n := min(len(p), st.credit, st.s.opt.MaxData, st.s.peer.maxData, maxFramePay)
		st.credit -= n
		st.mu.Unlock()
		if err := st.s.send(FData, st.id, p[:n]); err != nil {
			return total, err
		}
		total += n
		p = p[n:]
	}
	return total, nil
}

// CloseWrite half closes: the peer reads EOF after the data already sent.
func (st *Stream) CloseWrite() error {
	st.mu.Lock()
	if st.wfin || st.werr != nil {
		st.mu.Unlock()
		return nil
	}
	st.wfin = true
	st.mu.Unlock()
	return st.s.send(FFin, st.id, nil)
}

// Close is a full local close. The stream stays registered until the peer's FIN or RST arrives (or the
// session dies) so that data still in flight is answered with an RST rather than lost silently.
func (st *Stream) Close() error {
	st.mu.Lock()
	if st.closedLocal {
		st.mu.Unlock()
		return nil
	}
	st.closedLocal = true
	if st.rerr == nil {
		st.rerr = io.ErrClosedPipe
	}
	peerDone := st.rfin
	st.mu.Unlock()
	poke(st.readCh)
	err := st.CloseWrite()
	if peerDone {
		st.s.remove(st.id)
	}
	return err
}

type streamAddr string

func (a streamAddr) Network() string { return "tunnel" }
func (a streamAddr) String() string  { return string(a) }

func (st *Stream) LocalAddr() net.Addr {
	return streamAddr(fmt.Sprintf("tunnel:%s:%d", st.SNI, st.DstPort))
}
func (st *Stream) RemoteAddr() net.Addr { return net.TCPAddrFromAddrPort(st.Client) }
func (st *Stream) SetDeadline(t time.Time) error {
	st.rd.set(t)
	st.wd.set(t)
	return nil
}
func (st *Stream) SetReadDeadline(t time.Time) error  { st.rd.set(t); return nil }
func (st *Stream) SetWriteDeadline(t time.Time) error { st.wd.set(t); return nil }

// ---- deadlines (the net.Pipe pattern) ----

type deadline struct {
	mu     sync.Mutex
	timer  *time.Timer
	cancel chan struct{}
}

func makeDeadline() deadline { return deadline{cancel: make(chan struct{})} }

func isClosed(c chan struct{}) bool {
	select {
	case <-c:
		return true
	default:
		return false
	}
}

func (d *deadline) set(t time.Time) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if d.timer != nil && !d.timer.Stop() {
		<-d.cancel
	}
	d.timer = nil
	closed := isClosed(d.cancel)
	if t.IsZero() {
		if closed {
			d.cancel = make(chan struct{})
		}
		return
	}
	if dur := time.Until(t); dur > 0 {
		if closed {
			d.cancel = make(chan struct{})
		}
		c := d.cancel
		d.timer = time.AfterFunc(dur, func() { close(c) })
		return
	}
	if !closed {
		close(d.cancel)
	}
}

func (d *deadline) wait() chan struct{} {
	d.mu.Lock()
	defer d.mu.Unlock()
	return d.cancel
}

// ---- WAN delay emulation (test only) ----

type delayConn struct {
	net.Conn
	d   time.Duration
	q   chan delayItem
	cur []byte
	err error
}

type delayItem struct {
	at  time.Time
	b   []byte
	err error
}

// DelayReads delays everything read from c by d, in order, without limiting bandwidth. Wrap both ends
// of a tunnel with d/2 to emulate a path with round trip d. No Linux netem in the spike containers.
func DelayReads(c net.Conn, d time.Duration) net.Conn {
	dc := &delayConn{Conn: c, d: d, q: make(chan delayItem, 4096)}
	go func() {
		for {
			buf := make([]byte, 64<<10)
			n, err := c.Read(buf)
			dc.q <- delayItem{at: time.Now().Add(d), b: buf[:n], err: err}
			if err != nil {
				return
			}
		}
	}()
	return dc
}

func (dc *delayConn) Read(p []byte) (int, error) {
	for len(dc.cur) == 0 {
		if dc.err != nil {
			return 0, dc.err
		}
		it := <-dc.q
		time.Sleep(time.Until(it.at))
		dc.cur, dc.err = it.b, it.err
	}
	n := copy(p, dc.cur)
	dc.cur = dc.cur[n:]
	return n, nil
}
