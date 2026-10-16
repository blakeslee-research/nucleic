// The kernel gate golden (C1 W3): `GateGolden.text` rendered by the pre-move gate code at the W3
// base (sha256 of the text with its final newline: b94a7f3bbda769630987f10bfa002fc4cde375862fdb900a4c4a56e2b8a1de71).
// Generated, not edited: a plan change shows up here as a diff to review, never as a silent update.

enum GateGoldenText {
    static let v1 = #"""
## lock-seq-0
plan mode=observe roots=4 rules=0 bindings=3 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/a
  root /ctl/wt/b
  root /ctl/wt/o
  bind c=phys-1 e=exec-a s=3139fd4b08174886
  bind c=phys-1 e=exec-b s=09495faef9fa2ceb
  bind c=phys-1 e=exec-o s=6937b1130a0b84dd
## lock-seq-1
plan mode=observe roots=4 rules=2 bindings=3 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/a
  root /ctl/wt/b
  root /ctl/wt/o
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/a/Sources/x.swift
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/b/Sources/x.swift
  bind c=phys-1 e=exec-a s=3139fd4b08174886
  bind c=phys-1 e=exec-b s=09495faef9fa2ceb
  bind c=phys-1 e=exec-o s=6937b1130a0b84dd
## lock-seq-2
plan mode=enforce roots=4 rules=4 bindings=3 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/a
  root /ctl/wt/b
  root /ctl/wt/o
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/a/Sources/x.swift
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/docs
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/b/Sources/x.swift
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/b/docs
  bind c=phys-1 e=exec-a s=3139fd4b08174886
  bind c=phys-1 e=exec-b s=09495faef9fa2ceb
  bind c=phys-1 e=exec-o s=6937b1130a0b84dd
## lock-seq-3
plan mode=observe roots=4 rules=2 bindings=3 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/a
  root /ctl/wt/b
  root /ctl/wt/o
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/docs
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/b/docs
  bind c=phys-1 e=exec-a s=3139fd4b08174886
  bind c=phys-1 e=exec-b s=09495faef9fa2ceb
  bind c=phys-1 e=exec-o s=6937b1130a0b84dd
## worker-shares-identity
plan mode=enforce roots=2 rules=1 bindings=1 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/a
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/a/f.swift
  bind c=phys-1 e=exec-w s=3139fd4b08174886
## scratch-binds-owner
plan mode=observe roots=2 rules=2 bindings=1 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/b
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/b/README.md
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/b/Sources/x.swift
  bind c=ws-scr-bbbbbbbb-scratch1 e=* s=09495faef9fa2ceb
## scratch-shared-roots-ignored
plan mode=enforce roots=2 rules=1 bindings=1 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/b
  rule s=0000000000000000 r=1 w=0 e=0 /ctl/wt/b/.env
  bind c=ws-scr-bbbbbbbb-scratch1 e=* s=09495faef9fa2ceb
## scratch-wide-mounts
plan mode=observe roots=2 rules=3 bindings=1 dropped=0
  root /
  root /ctl/wt/a
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/a/y
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/z
  rule s=0000000000000000 r=1 w=0 e=0 /anything/.netrc
  bind c=phys-s e=* s=3139fd4b08174886
## off
plan mode=off roots=0 rules=0 bindings=0 dropped=0
## evidence-none
plan mode=observe roots=2 rules=0 bindings=1 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/a
  bind c=phys-1 e=e s=3139fd4b08174886
## evidence-shared-roots
plan mode=observe roots=3 rules=0 bindings=1 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/a
  root /sessions/s1/claude-home
  bind c=phys-1 e=e s=3139fd4b08174886
## evidence-over-cap
plan mode=observe roots=64 rules=0 bindings=1 dropped=9 digest=e2eecb878a42a25d
  root /ctl/repo/.git
  root /ctl/wt/a
  root /m/deep/0
  ...
  drop /m/deep/7
  drop /m/deep/8
  drop /m/deep/9
## evidence-credentials-observe
plan mode=observe roots=2 rules=3 bindings=1 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/a
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/k
  rule s=0000000000000000 r=1 w=0 e=0 /a/c/.npmrc
  rule s=0000000000000000 r=1 w=0 e=0 /sessions/s1/claude-home/.netrc
  bind c=phys-1 e=e s=3139fd4b08174886
## evidence-credentials-enforce
plan mode=enforce roots=2 rules=3 bindings=1 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/a
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/k
  rule s=0000000000000000 r=1 w=0 e=0 /a/c/.npmrc
  rule s=0000000000000000 r=1 w=0 e=0 /sessions/s1/claude-home/.netrc
  bind c=phys-1 e=e s=3139fd4b08174886
## evidence-credentials-off
plan mode=off roots=0 rules=0 bindings=0 dropped=0
## dup-and-unknown
plan mode=enforce roots=3 rules=2 bindings=4 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/a
  root /g
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/p
  rule s=f93c1404d28becd2 r=0 w=1 e=1 /ctl/wt/a/q
  bind c=phys-1 e=e1 s=3139fd4b08174886
  bind c=phys-1 e=e2 s=498865c7bd1f3959
  bind c=phys-1 e=e3 s=f93c1404d28becd2
  bind c=phys-1 e=e4 s=3139fd4b08174886
## malformed-holds
plan mode=observe roots=2 rules=2 bindings=1 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/a
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/a/b
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/ok
  bind c=phys-1 e=e s=3139fd4b08174886
## root-worktree
plan mode=observe roots=2 rules=1 bindings=1 dropped=0
  root /
  root /git
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /etc/x
  bind c=phys-1 e=e s=3139fd4b08174886
## member-roots-over-cap
plan mode=observe roots=64 rules=0 bindings=70 dropped=7 digest=a72b5ff2ece6347a
  root /w/0
  root /w/1
  root /w/10
  ...
  drop /w/7
  drop /w/8
  drop /w/9
## rules-over-cap
plan mode=enforce roots=2 rules=4096 bindings=1 dropped=0 digest=d3919ec8aad01db4
  root /ctl/repo/.git
  root /ctl/wt/a
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/f0
  ...
  rule s=0000000000000000 r=1 w=0 e=0 /creds/3
  rule s=0000000000000000 r=1 w=0 e=0 /creds/4
  bind c=phys-1 e=e s=3139fd4b08174886
## helpers
join /w a/./b -> /w/a/b
join /w/ a//b/ -> /w/a/b
join /w ../escape -> nil
join /w /abs -> nil
join /w  -> nil
join relative x -> nil
join / x -> /x
join /w/../v y -> /v/y
join /w <5000> -> nil
norm / -> /
norm /a/b/ -> /a/b
norm /a/./b/../c -> /a/c
norm a -> nil
norm //a//b -> /a/b
norm /.. -> /
norm <4103> -> nil
covers / /x -> true
covers /a /a -> true
covers /a /ab -> false
covers /a/ /a/b -> true
covers rel /rel/x -> false
covers /a/b /a -> false
subject AAAAAAAA-0000-0000-0000-000000000001 -> 3139fd4b08174886
subject BBBBBBBB-0000-0000-0000-000000000002 -> 09495faef9fa2ceb
subject CCCCCCCC-0000-0000-0000-000000000003 -> 264d190f74af2a60
subject  -> cbf29ce484222325
subject x -> af63f54c86021707
scratch-short ws-scr-abcd1234-scratch2-beta -> abcd1234
scratch-short ws-control -> nil
scratch-short ws-scr- -> nil
scratch-short ws-scr--x -> nil
scratch-short ws-scr-zz -> zz
rule-lock plan mode=observe roots=0 rules=1 bindings=0 dropped=0
  rule s=0000000000000007 r=0 w=1 e=1 /p
rule-report plan mode=observe roots=0 rules=1 bindings=0 dropped=0
  rule s=0000000000000000 r=1 w=0 e=0 /p
## events
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=observed target=/t/1 t=1000.0 seq=1 pid=1 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=0 id=ws-control#1
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=observed target=/t/2 t=1000.0 seq=2 pid=2 comm=comm2 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=0 id=ws-control#2
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=observed target=/t/3 t=1000.0 seq=3 pid=3 comm=comm3 op=- port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=0 id=ws-control#3
event c=ws-control s=- kind=exec verdict=observed target=/t/4 t=1000.0 seq=4 pid=4 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=1 id=ws-control#4
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=observed target=/t/5 t=1000.0 seq=5 pid=5 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=4242 gen= dropped=1 id=ws-control#5
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=wouldDeny target=/t/6 t=1000.0 seq=6 pid=6 comm=comm1 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=1 id=ws-control#6
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=wouldDeny target=/t/7 t=1000.0 seq=7 pid=7 comm=comm2 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=1 id=ws-control#7
event c=ws-control s=- kind=exec verdict=wouldDeny target=/t/8 t=1000.0 seq=8 pid=8 comm=comm3 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=2 id=ws-control#8
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=wouldDeny target=/t/9 t=1000.0 seq=9 pid=9 comm=comm4 op=- port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=2 id=ws-control#9
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=wouldDeny target=/t/10 t=1000.0 seq=10 pid=10 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=- gen= dropped=2 id=ws-control#10
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=denied target=/t/11 t=1000.0 seq=11 pid=11 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=2 id=ws-control#11
event c=ws-control s=- kind=exec verdict=denied target=/t/12 t=1000.0 seq=12 pid=12 comm=comm2 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=3 id=ws-control#12
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=denied target=/t/13 t=1000.0 seq=13 pid=13 comm=comm3 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=3 id=ws-control#13
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=denied target=/t/14 t=1000.0 seq=14 pid=14 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=3 id=ws-control#14
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=denied target=/t/15 t=1000.0 seq=15 pid=15 comm=comm0 op=- port=- subj=0000000000000000 cg=4242 gen= dropped=3 id=ws-control#15
event c=ws-control s=- kind=exec verdict=observed target=/t/16 t=1000.0 seq=16 pid=16 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=4 id=ws-control#16
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=observed target=/t/17 t=1000.0 seq=17 pid=17 comm=comm2 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=4 id=ws-control#17
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=observed target=/t/18 t=1000.0 seq=18 pid=18 comm=comm3 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=4 id=ws-control#18
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=observed target=/t/19 t=1000.0 seq=19 pid=19 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=4 id=ws-control#19
event c=ws-control s=- kind=exec verdict=observed target=/t/20 t=1000.0 seq=20 pid=20 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=- gen= dropped=5 id=ws-control#20
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=observed target=/t/21 t=1000.0 seq=21 pid=21 comm=comm1 op=- port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=5 id=ws-control#21
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=observed target=/t/22 t=1000.0 seq=22 pid=22 comm=comm2 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=5 id=ws-control#22
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=observed target=/t/23 t=1000.0 seq=23 pid=23 comm=comm3 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=5 id=ws-control#23
event c=ws-control s=- kind=exec verdict=observed target=/t/24 t=1000.0 seq=24 pid=24 comm=comm4 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=6 id=ws-control#24
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=exec verdict=observed target=/t/25 t=1000.0 seq=25 pid=25 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=4242 gen= dropped=6 id=ws-control#25
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=observed target=/t/26 t=1000.0 seq=26 pid=26 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=6 id=ws-control#26
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=observed target=/t/27 t=1000.0 seq=27 pid=27 comm=comm2 op=1 port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=6 id=ws-control#27
event c=ws-control s=- kind=write verdict=observed target=/t/28 t=1000.0 seq=28 pid=28 comm=comm3 op=8 port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=7 id=ws-control#28
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=observed target=/t/29 t=1000.0 seq=29 pid=29 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=7 id=ws-control#29
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=observed target=/t/30 t=1000.0 seq=30 pid=30 comm=comm0 op=- port=- subj=0000000000000000 cg=- gen= dropped=7 id=ws-control#30
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=wouldDeny target=/t/31 t=1000.0 seq=31 pid=31 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=7 id=ws-control#31
event c=ws-control s=- kind=write verdict=wouldDeny target=/t/32 t=1000.0 seq=32 pid=32 comm=comm2 op=1 port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=8 id=ws-control#32
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=wouldDeny target=/t/33 t=1000.0 seq=33 pid=33 comm=comm3 op=8 port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=8 id=ws-control#33
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=wouldDeny target=/t/34 t=1000.0 seq=34 pid=34 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=8 id=ws-control#34
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=wouldDeny target=/t/35 t=1000.0 seq=35 pid=35 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=4242 gen= dropped=8 id=ws-control#35
event c=ws-control s=- kind=write verdict=denied target=/t/36 t=1000.0 seq=36 pid=36 comm=comm1 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=9 id=ws-control#36
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=denied target=/t/37 t=1000.0 seq=37 pid=37 comm=comm2 op=1 port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=9 id=ws-control#37
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=denied target=/t/38 t=1000.0 seq=38 pid=38 comm=comm3 op=8 port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=9 id=ws-control#38
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=denied target=/t/39 t=1000.0 seq=39 pid=39 comm=comm4 op=- port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=9 id=ws-control#39
event c=ws-control s=- kind=write verdict=denied target=/t/40 t=1000.0 seq=40 pid=40 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=- gen= dropped=10 id=ws-control#40
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=observed target=/t/41 t=1000.0 seq=41 pid=41 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=10 id=ws-control#41
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=observed target=/t/42 t=1000.0 seq=42 pid=42 comm=comm2 op=1 port=- subj=0000000000000000 cg=- gen=gen-1 dropped=10 id=ws-control#42
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=observed target=/t/43 t=1000.0 seq=43 pid=43 comm=comm3 op=8 port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=10 id=ws-control#43
event c=ws-control s=- kind=write verdict=observed target=/t/44 t=1000.0 seq=44 pid=44 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=11 id=ws-control#44
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=observed target=/t/45 t=1000.0 seq=45 pid=45 comm=comm0 op=- port=- subj=0000000000000000 cg=4242 gen= dropped=11 id=ws-control#45
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=observed target=/t/46 t=1000.0 seq=46 pid=46 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=11 id=ws-control#46
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=observed target=/t/47 t=1000.0 seq=47 pid=47 comm=comm2 op=1 port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=11 id=ws-control#47
event c=ws-control s=- kind=write verdict=observed target=/t/48 t=1000.0 seq=48 pid=48 comm=comm3 op=8 port=- subj=0000000000000000 cg=- gen=gen-1 dropped=12 id=ws-control#48
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=observed target=/t/49 t=1000.0 seq=49 pid=49 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=12 id=ws-control#49
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=observed target=/t/50 t=1000.0 seq=50 pid=50 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=- gen= dropped=12 id=ws-control#50
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=observed target=/t/51 t=1000.0 seq=51 pid=51 comm=comm1 op=- port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=12 id=ws-control#51
event c=ws-control s=- kind=credentialRead verdict=observed target=/t/52 t=1000.0 seq=52 pid=52 comm=comm2 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=13 id=ws-control#52
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=observed target=/t/53 t=1000.0 seq=53 pid=53 comm=comm3 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=13 id=ws-control#53
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=observed target=/t/54 t=1000.0 seq=54 pid=54 comm=comm4 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=13 id=ws-control#54
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=observed target=/t/55 t=1000.0 seq=55 pid=55 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=4242 gen= dropped=13 id=ws-control#55
event c=ws-control s=- kind=credentialRead verdict=wouldDeny target=/t/56 t=1000.0 seq=56 pid=56 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=14 id=ws-control#56
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=wouldDeny target=/t/57 t=1000.0 seq=57 pid=57 comm=comm2 op=- port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=14 id=ws-control#57
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=wouldDeny target=/t/58 t=1000.0 seq=58 pid=58 comm=comm3 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=14 id=ws-control#58
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=wouldDeny target=/t/59 t=1000.0 seq=59 pid=59 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=14 id=ws-control#59
event c=ws-control s=- kind=credentialRead verdict=wouldDeny target=/t/60 t=1000.0 seq=60 pid=60 comm=comm0 op=- port=- subj=0000000000000000 cg=- gen= dropped=15 id=ws-control#60
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=denied target=/t/61 t=1000.0 seq=61 pid=61 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=15 id=ws-control#61
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=denied target=/t/62 t=1000.0 seq=62 pid=62 comm=comm2 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=15 id=ws-control#62
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=denied target=/t/63 t=1000.0 seq=63 pid=63 comm=comm3 op=- port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=15 id=ws-control#63
event c=ws-control s=- kind=credentialRead verdict=denied target=/t/64 t=1000.0 seq=64 pid=64 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=16 id=ws-control#64
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=denied target=/t/65 t=1000.0 seq=65 pid=65 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=4242 gen= dropped=16 id=ws-control#65
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=observed target=/t/66 t=1000.0 seq=66 pid=66 comm=comm1 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=16 id=ws-control#66
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=observed target=/t/67 t=1000.0 seq=67 pid=67 comm=comm2 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=16 id=ws-control#67
event c=ws-control s=- kind=credentialRead verdict=observed target=/t/68 t=1000.0 seq=68 pid=68 comm=comm3 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=17 id=ws-control#68
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=observed target=/t/69 t=1000.0 seq=69 pid=69 comm=comm4 op=- port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=17 id=ws-control#69
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=observed target=/t/70 t=1000.0 seq=70 pid=70 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=- gen= dropped=17 id=ws-control#70
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=observed target=/t/71 t=1000.0 seq=71 pid=71 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=17 id=ws-control#71
event c=ws-control s=- kind=credentialRead verdict=observed target=/t/72 t=1000.0 seq=72 pid=72 comm=comm2 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=18 id=ws-control#72
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=observed target=/t/73 t=1000.0 seq=73 pid=73 comm=comm3 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=18 id=ws-control#73
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=observed target=/t/74 t=1000.0 seq=74 pid=74 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=18 id=ws-control#74
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=credentialRead verdict=observed target=/t/75 t=1000.0 seq=75 pid=75 comm=comm0 op=- port=- subj=0000000000000000 cg=4242 gen= dropped=18 id=ws-control#75
event c=ws-control s=- kind=connect verdict=observed target=/t/76 t=1000.0 seq=76 pid=76 comm=comm1 op=- port=0 subj=3139fd4b08174886 cg=- gen=gen-1 dropped=19 id=ws-control#76
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=observed target=/t/77 t=1000.0 seq=77 pid=77 comm=comm2 op=- port=1 subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=19 id=ws-control#77
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=observed target=/t/78 t=1000.0 seq=78 pid=78 comm=comm3 op=- port=8 subj=0000000000000000 cg=- gen=gen-1 dropped=19 id=ws-control#78
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=observed target=/t/79 t=1000.0 seq=79 pid=79 comm=comm4 op=- port=9 subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=19 id=ws-control#79
event c=ws-control s=- kind=connect verdict=observed target=/t/80 t=1000.0 seq=80 pid=80 comm=comm0 op=- port=443 subj=3139fd4b08174886 cg=- gen= dropped=20 id=ws-control#80
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=wouldDeny target=/t/81 t=1000.0 seq=81 pid=81 comm=comm1 op=- port=0 subj=0000000000000000 cg=4242 gen=gen-1 dropped=20 id=ws-control#81
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=wouldDeny target=/t/82 t=1000.0 seq=82 pid=82 comm=comm2 op=- port=1 subj=3139fd4b08174886 cg=- gen=gen-1 dropped=20 id=ws-control#82
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=wouldDeny target=/t/83 t=1000.0 seq=83 pid=83 comm=comm3 op=- port=8 subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=20 id=ws-control#83
event c=ws-control s=- kind=connect verdict=wouldDeny target=/t/84 t=1000.0 seq=84 pid=84 comm=comm4 op=- port=9 subj=0000000000000000 cg=- gen=gen-1 dropped=21 id=ws-control#84
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=wouldDeny target=/t/85 t=1000.0 seq=85 pid=85 comm=comm0 op=- port=443 subj=3139fd4b08174886 cg=4242 gen= dropped=21 id=ws-control#85
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=denied target=/t/86 t=1000.0 seq=86 pid=86 comm=comm1 op=- port=0 subj=3139fd4b08174886 cg=- gen=gen-1 dropped=21 id=ws-control#86
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=denied target=/t/87 t=1000.0 seq=87 pid=87 comm=comm2 op=- port=1 subj=0000000000000000 cg=4242 gen=gen-1 dropped=21 id=ws-control#87
event c=ws-control s=- kind=connect verdict=denied target=/t/88 t=1000.0 seq=88 pid=88 comm=comm3 op=- port=8 subj=3139fd4b08174886 cg=- gen=gen-1 dropped=22 id=ws-control#88
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=denied target=/t/89 t=1000.0 seq=89 pid=89 comm=comm4 op=- port=9 subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=22 id=ws-control#89
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=denied target=/t/90 t=1000.0 seq=90 pid=90 comm=comm0 op=- port=443 subj=0000000000000000 cg=- gen= dropped=22 id=ws-control#90
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=observed target=/t/91 t=1000.0 seq=91 pid=91 comm=comm1 op=- port=0 subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=22 id=ws-control#91
event c=ws-control s=- kind=connect verdict=observed target=/t/92 t=1000.0 seq=92 pid=92 comm=comm2 op=- port=1 subj=3139fd4b08174886 cg=- gen=gen-1 dropped=23 id=ws-control#92
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=observed target=/t/93 t=1000.0 seq=93 pid=93 comm=comm3 op=- port=8 subj=0000000000000000 cg=4242 gen=gen-1 dropped=23 id=ws-control#93
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=observed target=/t/94 t=1000.0 seq=94 pid=94 comm=comm4 op=- port=9 subj=3139fd4b08174886 cg=- gen=gen-1 dropped=23 id=ws-control#94
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=observed target=/t/95 t=1000.0 seq=95 pid=95 comm=comm0 op=- port=443 subj=3139fd4b08174886 cg=4242 gen= dropped=23 id=ws-control#95
event c=ws-control s=- kind=connect verdict=observed target=/t/96 t=1000.0 seq=96 pid=96 comm=comm1 op=- port=0 subj=0000000000000000 cg=- gen=gen-1 dropped=24 id=ws-control#96
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=observed target=/t/97 t=1000.0 seq=97 pid=97 comm=comm2 op=- port=1 subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=24 id=ws-control#97
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=observed target=/t/98 t=1000.0 seq=98 pid=98 comm=comm3 op=- port=8 subj=3139fd4b08174886 cg=- gen=gen-1 dropped=24 id=ws-control#98
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=connect verdict=observed target=/t/99 t=1000.0 seq=99 pid=99 comm=comm4 op=- port=9 subj=0000000000000000 cg=4242 gen=gen-1 dropped=24 id=ws-control#99
event c=ws-control s=- kind=connect verdict=observed target=/t/100 t=1000.0 seq=100 pid=100 comm=comm0 op=- port=443 subj=3139fd4b08174886 cg=- gen= dropped=25 id=ws-control#100
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=observed target=/t/101 t=1000.0 seq=101 pid=101 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=25 id=ws-control#101
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=observed target=/t/102 t=1000.0 seq=102 pid=102 comm=comm2 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=25 id=ws-control#102
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=observed target=/t/103 t=1000.0 seq=103 pid=103 comm=comm3 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=25 id=ws-control#103
event c=ws-control s=- kind=mount verdict=observed target=/t/104 t=1000.0 seq=104 pid=104 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=26 id=ws-control#104
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=observed target=/t/105 t=1000.0 seq=105 pid=105 comm=comm0 op=- port=- subj=0000000000000000 cg=4242 gen= dropped=26 id=ws-control#105
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=wouldDeny target=/t/106 t=1000.0 seq=106 pid=106 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=26 id=ws-control#106
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=wouldDeny target=/t/107 t=1000.0 seq=107 pid=107 comm=comm2 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=26 id=ws-control#107
event c=ws-control s=- kind=mount verdict=wouldDeny target=/t/108 t=1000.0 seq=108 pid=108 comm=comm3 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=27 id=ws-control#108
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=wouldDeny target=/t/109 t=1000.0 seq=109 pid=109 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=27 id=ws-control#109
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=wouldDeny target=/t/110 t=1000.0 seq=110 pid=110 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=- gen= dropped=27 id=ws-control#110
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=denied target=/t/111 t=1000.0 seq=111 pid=111 comm=comm1 op=- port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=27 id=ws-control#111
event c=ws-control s=- kind=mount verdict=denied target=/t/112 t=1000.0 seq=112 pid=112 comm=comm2 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=28 id=ws-control#112
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=denied target=/t/113 t=1000.0 seq=113 pid=113 comm=comm3 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=28 id=ws-control#113
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=denied target=/t/114 t=1000.0 seq=114 pid=114 comm=comm4 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=28 id=ws-control#114
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=denied target=/t/115 t=1000.0 seq=115 pid=115 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=4242 gen= dropped=28 id=ws-control#115
event c=ws-control s=- kind=mount verdict=observed target=/t/116 t=1000.0 seq=116 pid=116 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=29 id=ws-control#116
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=observed target=/t/117 t=1000.0 seq=117 pid=117 comm=comm2 op=- port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=29 id=ws-control#117
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=observed target=/t/118 t=1000.0 seq=118 pid=118 comm=comm3 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=29 id=ws-control#118
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=observed target=/t/119 t=1000.0 seq=119 pid=119 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=29 id=ws-control#119
event c=ws-control s=- kind=mount verdict=observed target=/t/120 t=1000.0 seq=120 pid=120 comm=comm0 op=- port=- subj=0000000000000000 cg=- gen= dropped=30 id=ws-control#120
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=observed target=/t/121 t=1000.0 seq=121 pid=121 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=30 id=ws-control#121
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=observed target=/t/122 t=1000.0 seq=122 pid=122 comm=comm2 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=30 id=ws-control#122
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=observed target=/t/123 t=1000.0 seq=123 pid=123 comm=comm3 op=- port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=30 id=ws-control#123
event c=ws-control s=- kind=mount verdict=observed target=/t/124 t=1000.0 seq=124 pid=124 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=31 id=ws-control#124
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=mount verdict=observed target=/t/125 t=1000.0 seq=125 pid=125 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=4242 gen= dropped=31 id=ws-control#125
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=observed target=/t/126 t=1000.0 seq=126 pid=126 comm=comm1 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=31 id=ws-control#126
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=observed target=/t/127 t=1000.0 seq=127 pid=127 comm=comm2 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=31 id=ws-control#127
event c=ws-control s=- kind=unknown verdict=observed target=/t/128 t=1000.0 seq=128 pid=128 comm=comm3 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=32 id=ws-control#128
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=observed target=/t/129 t=1000.0 seq=129 pid=129 comm=comm4 op=- port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=32 id=ws-control#129
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=observed target=/t/130 t=1000.0 seq=130 pid=130 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=- gen= dropped=32 id=ws-control#130
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=wouldDeny target=/t/131 t=1000.0 seq=131 pid=131 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=32 id=ws-control#131
event c=ws-control s=- kind=unknown verdict=wouldDeny target=/t/132 t=1000.0 seq=132 pid=132 comm=comm2 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=33 id=ws-control#132
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=wouldDeny target=/t/133 t=1000.0 seq=133 pid=133 comm=comm3 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=33 id=ws-control#133
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=wouldDeny target=/t/134 t=1000.0 seq=134 pid=134 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=33 id=ws-control#134
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=wouldDeny target=/t/135 t=1000.0 seq=135 pid=135 comm=comm0 op=- port=- subj=0000000000000000 cg=4242 gen= dropped=33 id=ws-control#135
event c=ws-control s=- kind=unknown verdict=denied target=/t/136 t=1000.0 seq=136 pid=136 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=34 id=ws-control#136
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=denied target=/t/137 t=1000.0 seq=137 pid=137 comm=comm2 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=34 id=ws-control#137
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=denied target=/t/138 t=1000.0 seq=138 pid=138 comm=comm3 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=34 id=ws-control#138
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=denied target=/t/139 t=1000.0 seq=139 pid=139 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=34 id=ws-control#139
event c=ws-control s=- kind=unknown verdict=denied target=/t/140 t=1000.0 seq=140 pid=140 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=- gen= dropped=35 id=ws-control#140
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=observed target=/t/141 t=1000.0 seq=141 pid=141 comm=comm1 op=- port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=35 id=ws-control#141
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=observed target=/t/142 t=1000.0 seq=142 pid=142 comm=comm2 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=35 id=ws-control#142
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=observed target=/t/143 t=1000.0 seq=143 pid=143 comm=comm3 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=35 id=ws-control#143
event c=ws-control s=- kind=unknown verdict=observed target=/t/144 t=1000.0 seq=144 pid=144 comm=comm4 op=- port=- subj=0000000000000000 cg=- gen=gen-1 dropped=36 id=ws-control#144
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=observed target=/t/145 t=1000.0 seq=145 pid=145 comm=comm0 op=- port=- subj=3139fd4b08174886 cg=4242 gen= dropped=36 id=ws-control#145
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=observed target=/t/146 t=1000.0 seq=146 pid=146 comm=comm1 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=36 id=ws-control#146
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=observed target=/t/147 t=1000.0 seq=147 pid=147 comm=comm2 op=- port=- subj=0000000000000000 cg=4242 gen=gen-1 dropped=36 id=ws-control#147
event c=ws-control s=- kind=unknown verdict=observed target=/t/148 t=1000.0 seq=148 pid=148 comm=comm3 op=- port=- subj=3139fd4b08174886 cg=- gen=gen-1 dropped=37 id=ws-control#148
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=observed target=/t/149 t=1000.0 seq=149 pid=149 comm=comm4 op=- port=- subj=3139fd4b08174886 cg=4242 gen=gen-1 dropped=37 id=ws-control#149
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=unknown verdict=observed target=/t/150 t=1000.0 seq=150 pid=150 comm=comm0 op=- port=- subj=0000000000000000 cg=- gen= dropped=37 id=ws-control#150
## coordinator
# C1
push ctl/g1
plan mode=observe roots=2 rules=0 bindings=0 dropped=0
  root /ctl
  root /sessions
env ws-control status=gate: observe (2 subjects) mode=observe scratch=false roots=["/ctl", "/sessions"] dropped=[] creds=0 members=[]
push ctl/g1
plan mode=observe roots=4 rules=2 bindings=1 dropped=0
  root /ctl
  root /ctl/repo/.git
  root /ctl/wt/a
  root /sessions
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.npmrc
  bind c=phys-1 e=exec-a s=3139fd4b08174886
env ws-control status=gate: observe (2 subjects) mode=observe scratch=false roots=["/ctl", "/ctl/repo/.git", "/ctl/wt/a", "/sessions"] dropped=[] creds=2 members=["AAAAAAAA/AAAAAAAA"]
push ctl/g1
plan mode=observe roots=4 rules=4 bindings=2 dropped=0
  root /ctl
  root /ctl/repo/.git
  root /ctl/wt/a
  root /sessions
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.npmrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/CCCCCCCC/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/CCCCCCCC/.npmrc
  bind c=phys-1 e=exec-a s=3139fd4b08174886
  bind c=phys-1 e=exec-w s=3139fd4b08174886
env ws-control status=gate: observe (2 subjects) mode=observe scratch=false roots=["/ctl", "/ctl/repo/.git", "/ctl/wt/a", "/sessions"] dropped=[] creds=4 members=["AAAAAAAA/AAAAAAAA", "CCCCCCCC/AAAAAAAA"]
push ctl/g1
plan mode=observe roots=5 rules=6 bindings=3 dropped=0
  root /ctl
  root /ctl/repo/.git
  root /ctl/wt/a
  root /ctl/wt/b
  root /sessions
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.npmrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/BBBBBBBB/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/BBBBBBBB/.npmrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/CCCCCCCC/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/CCCCCCCC/.npmrc
  bind c=phys-1 e=exec-a s=3139fd4b08174886
  bind c=phys-1 e=exec-w s=3139fd4b08174886
  bind c=phys-1 e=exec-b s=09495faef9fa2ceb
env ws-control status=gate: observe (2 subjects) mode=observe scratch=false roots=["/ctl", "/ctl/repo/.git", "/ctl/wt/a", "/ctl/wt/b", "/sessions"] dropped=[] creds=6 members=["AAAAAAAA/AAAAAAAA", "CCCCCCCC/AAAAAAAA", "BBBBBBBB/BBBBBBBB"]
push ctl/g1
plan mode=observe roots=5 rules=6 bindings=4 dropped=0
  root /ctl
  root /ctl/repo/.git
  root /ctl/wt/a
  root /ctl/wt/b
  root /sessions
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.npmrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/BBBBBBBB/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/BBBBBBBB/.npmrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/CCCCCCCC/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/CCCCCCCC/.npmrc
  bind c=phys-1 e=exec-a s=3139fd4b08174886
  bind c=phys-1 e=exec-w s=3139fd4b08174886
  bind c=phys-1 e=exec-b s=09495faef9fa2ceb
  bind c=phys-1 e=exec-s s=f93c1404d28becd2
push ctl/g1
plan mode=observe roots=5 rules=10 bindings=4 dropped=0
  root /ctl
  root /ctl/repo/.git
  root /ctl/wt/a
  root /ctl/wt/b
  root /sessions
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/docs
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/a/x.swift
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/b/docs
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/b/x.swift
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.npmrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/BBBBBBBB/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/BBBBBBBB/.npmrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/CCCCCCCC/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/CCCCCCCC/.npmrc
  bind c=phys-1 e=exec-a s=3139fd4b08174886
  bind c=phys-1 e=exec-w s=3139fd4b08174886
  bind c=phys-1 e=exec-b s=09495faef9fa2ceb
  bind c=phys-1 e=exec-s s=f93c1404d28becd2
push ctl/g1
plan mode=enforce roots=5 rules=10 bindings=4 dropped=0
  root /ctl
  root /ctl/repo/.git
  root /ctl/wt/a
  root /ctl/wt/b
  root /sessions
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/docs
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/a/x.swift
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/b/docs
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/b/x.swift
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.npmrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/BBBBBBBB/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/BBBBBBBB/.npmrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/CCCCCCCC/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/CCCCCCCC/.npmrc
  bind c=phys-1 e=exec-a s=3139fd4b08174886
  bind c=phys-1 e=exec-w s=3139fd4b08174886
  bind c=phys-1 e=exec-b s=09495faef9fa2ceb
  bind c=phys-1 e=exec-s s=f93c1404d28becd2
push ctl/g1
plan mode=off roots=0 rules=0 bindings=0 dropped=0
env ws-control status=gate: off mode=- scratch=false roots=[] dropped=[] creds=0 members=["AAAAAAAA/AAAAAAAA", "CCCCCCCC/AAAAAAAA", "BBBBBBBB/BBBBBBBB"]
push ctl/g1
plan mode=observe roots=5 rules=10 bindings=5 dropped=0
  root /ctl
  root /ctl/repo/.git
  root /ctl/wt/a
  root /ctl/wt/b
  root /sessions
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/docs
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/a/x.swift
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/b/docs
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/b/x.swift
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.npmrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/BBBBBBBB/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/BBBBBBBB/.npmrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/CCCCCCCC/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/CCCCCCCC/.npmrc
  bind c=phys-1 e=exec-a s=3139fd4b08174886
  bind c=phys-1 e=exec-w s=3139fd4b08174886
  bind c=phys-1 e=exec-b s=09495faef9fa2ceb
  bind c=phys-1 e=exec-s s=f93c1404d28becd2
  bind c=phys-1 e=exec-off s=3139fd4b08174886
env ws-control status=gate: observe (2 subjects) mode=observe scratch=false roots=["/ctl", "/ctl/repo/.git", "/ctl/wt/a", "/ctl/wt/b", "/sessions"] dropped=[] creds=6 members=["AAAAAAAA/AAAAAAAA", "CCCCCCCC/AAAAAAAA", "BBBBBBBB/BBBBBBBB"]
status phys-1 gate: observe (2 subjects)
by-logical ["ws-control=gate: observe (2 subjects)"]
status phys-1 nil
# C2
push scr/g1
plan mode=observe roots=2 rules=2 bindings=1 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/b
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/b/docs
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/b/x.swift
  bind c=phys-scr e=* s=09495faef9fa2ceb
env ws-scr-bbbbbbbb-box status=gate: observe (2 subjects) mode=observe scratch=true roots=["/ctl/repo/.git", "/ctl/wt/b"] dropped=[] creds=0 members=["BBBBBBBB/BBBBBBBB"]
push scr-unknown/g1
plan mode=observe roots=1 rules=0 bindings=0 dropped=0
  root /ctl/wt/b
env ws-scr-ffffffff-box status=gate: observe (2 subjects) mode=observe scratch=false roots=["/ctl/wt/b"] dropped=[] creds=0 members=[]
# C3
status phys-1 gate: pending
push early/g1
plan mode=observe roots=4 rules=2 bindings=1 dropped=0
  root /ctl
  root /ctl/repo/.git
  root /ctl/wt/a
  root /sessions
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/docs
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/a/x.swift
  bind c=phys-1 e=exec-a s=3139fd4b08174886
env ws-control status=gate: observe (2 subjects) mode=observe scratch=false roots=["/ctl", "/ctl/repo/.git", "/ctl/wt/a", "/sessions"] dropped=[] creds=0 members=["AAAAAAAA/AAAAAAAA"]
status phys-1 gate: observe (2 subjects)
push off/g1
plan mode=off roots=0 rules=0 bindings=0 dropped=0
status phys-1 gate: off
# C4
push stock/g1
plan mode=observe roots=0 rules=0 bindings=0 dropped=0
env ws-stock status=gate: unavailable (kernel has no hydrangeaos_gate) mode=- scratch=false roots=[] dropped=[] creds=0 members=[]
push old/g1
plan mode=observe roots=0 rules=0 bindings=0 dropped=0
env ws-old status=gate: unavailable (vminit lacks the gate RPCs) mode=- scratch=false roots=[] dropped=[] creds=0 members=[]
push failing/g1
plan mode=observe roots=0 rules=0 bindings=0 dropped=0
env ws-failing status=gate: error (deadline exceeded) mode=- scratch=false roots=[] dropped=[] creds=0 members=[]
push failing/g1
plan mode=observe roots=2 rules=4 bindings=1 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/a
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/docs
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/a/x.swift
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.npmrc
  bind c=failing e=e s=3139fd4b08174886
env ws-failing status=gate: error (deadline exceeded) mode=- scratch=false roots=[] dropped=[] creds=0 members=["AAAAAAAA/AAAAAAAA"]
push failing/g1
plan mode=observe roots=2 rules=4 bindings=1 dropped=0
  root /ctl/repo/.git
  root /ctl/wt/a
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/docs
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/a/x.swift
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.netrc
  rule s=0000000000000000 r=1 w=0 e=0 /home/AAAAAAAA/.npmrc
  bind c=failing e=e s=3139fd4b08174886
status stock gate: unavailable (kernel has no hydrangeaos_gate)
status old gate: unavailable (vminit lacks the gate RPCs)
status failing gate: error (deadline exceeded)
subscriptions stock=0 old=0
# C5
env ws-control status=gate: observe (2 subjects) mode=observe scratch=false roots=["/ctl", "/sessions"] dropped=[] creds=0 members=[]
env ws-control status=gate: observe (2 subjects) mode=observe scratch=false roots=["/ctl", "/ctl/repo/.git", "/ctl/wt/a", "/sessions"] dropped=[] creds=0 members=["AAAAAAAA/AAAAAAAA"]
env ws-control status=gate: observe (2 subjects) mode=observe scratch=false roots=["/ctl", "/ctl/repo/.git", "/ctl/wt/a", "/ctl/wt/b", "/sessions"] dropped=[] creds=0 members=["AAAAAAAA/AAAAAAAA", "BBBBBBBB/BBBBBBBB"]
plan mode=observe roots=5 rules=4 bindings=256 dropped=0 digest=47ccbba51b2c0de0
  root /ctl
  root /ctl/repo/.git
  root /ctl/wt/a
  ...
  bind c=phys-1 e=e297 s=09495faef9fa2ceb
  bind c=phys-1 e=e298 s=3139fd4b08174886
  bind c=phys-1 e=e299 s=09495faef9fa2ceb
# C6
push ev/g1
plan mode=observe roots=2 rules=0 bindings=0 dropped=0
  root /ctl
  root /sessions
env ws-control status=gate: observe (2 subjects) mode=observe scratch=false roots=["/ctl", "/sessions"] dropped=[] creds=0 members=[]
push ev/g1
plan mode=observe roots=4 rules=2 bindings=1 dropped=0
  root /ctl
  root /ctl/repo/.git
  root /ctl/wt/a
  root /sessions
  rule s=09495faef9fa2ceb r=0 w=1 e=1 /ctl/wt/a/docs
  rule s=3139fd4b08174886 r=0 w=1 e=1 /ctl/wt/a/x.swift
  bind c=phys-1 e=exec-a s=3139fd4b08174886
env ws-control status=gate: observe (2 subjects) mode=observe scratch=false roots=["/ctl", "/ctl/repo/.git", "/ctl/wt/a", "/sessions"] dropped=[] creds=0 members=["AAAAAAAA/AAAAAAAA"]
event c=ws-control s=AAAAAAAA-0000-0000-0000-000000000001 kind=write verdict=wouldDeny target=/ctl/wt/a/x.swift t=0.0 seq=1 pid=10 comm=python3 op=1 port=- subj=3139fd4b08174886 cg=77 gen=g1 dropped=3 id=ws-control#1
event c=ws-control s=- kind=exec verdict=observed target=/bin/sh t=0.0 seq=2 pid=11 comm=sh op=- port=- subj=0000000000003039 cg=- gen=g1 dropped=0 id=ws-control#2
event c=ws-control s=- kind=connect verdict=observed target=tcp4 1.2.3.4:443 t=0.0 seq=3 pid=12 comm=curl op=- port=443 subj=0000000000000000 cg=- gen=g1 dropped=2 id=ws-control#3
guest-dropped 3
push ev/g2
plan mode=observe roots=2 rules=0 bindings=0 dropped=0
  root /ctl
  root /sessions
env ws-control status=gate: observe (2 subjects) mode=observe scratch=false roots=["/ctl", "/sessions"] dropped=[] creds=0 members=[]
guest-dropped-after-replace 0
"""#
}
