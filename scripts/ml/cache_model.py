#!/usr/bin/env python3
"""
Cycle-level Python model of the reconfigurable cache system.

Mirrors, cycle for cycle, the RTL in rtl/:
  * cache_controller.v  (4 physical ways, runtime cfg, stream buffer, read
                          buffer, posted word writes, way flush on shrink)
  * main_memory.v       (one request at a time, MEM_LATENCY = 20)
  * workload_tuner.v    (UMON shadow directory, window features, decision
                          tree, hysteresis, preset ROM)
  * the CPU driver of tb/tb_mem_sys.v (when a request is issued, when the
    response is seen), so cycle counts can be compared with XSIM directly.

Only tags / state are modelled, not data. Energy uses the same constants
as the testbench:
  E = E_PROBE * ways probed per access + E_LINE * line transfers
      + E_WORD * word writes + E_LEAK * active ways per cycle
"""

import copy

# ---------------------------------------------------------------- constants
NUM_SETS, SET_BITS = 16, 4
LINE_BYTES = 16
MEM_LATENCY = 20
WINDOW = 32
HYST = 2
# Way sizing (power gating) from the UMON shadow directory. Per window the
# extra misses that 1 way / 2 ways would have had (x1 = m1 - m4, x2 = m2 - m4)
# are smoothed: E = E - E/8 + 2x (units of 1/16 miss, i.e. E = 16 x on
# average). A PLRU preset's way count is capped: shrink when the smoothed
# extra misses of the smaller size are <= WS_LO, grow when those of the current
# size exceed WS_HI (or one window shows >= WS_FAST extra misses). The gap
# between WS_LO and WS_HI keeps a workload sitting near the threshold from
# flip-flopping.
WS_ON = True
WS_LO = 12      # 0.75 extra misses per window
WS_HI = 32      # 2.0
WS_FAST = 8
WS_EMAX = 1023

E_PROBE, E_LINE, E_WORD, E_LEAK = 1.0, 40.0, 12.0, 0.02

IDLE, CMP, WB, ALLOC, FLUSH, FLUSH_WAIT = range(6)

CFG_RESET = 0b0_00_0_0_00_10

# preset id -> cfg word {bypass, pf[1:0], nwa, wt, repl[1:0], ways[1:0]}
PRESETS = {
    0: (0b0_00_0_0_00_10, "4w PLRU WB (baseline)"),
    1: (0b0_00_0_0_00_01, "2w PLRU WB"),
    2: (0b0_00_0_0_00_00, "1w direct-mapped"),
    3: (0b0_00_0_0_11_10, "4w BIP"),
    4: (0b0_00_0_0_11_01, "2w BIP"),
    5: (0b0_01_0_0_00_10, "4w next-line prefetch"),
    6: (0b1_01_0_0_00_00, "1w next-line + bypass"),
    7: (0b0_10_0_0_00_10, "4w stride prefetch"),
    8: (0b1_01_1_1_00_00, "1w WT+NWA next-line + bypass"),
    9: (0b0_00_0_0_10_10, "4w random"),
    10: (0b0_00_0_0_01_10, "4w FIFO"),
    11: (0b0_01_0_0_00_01, "2w next-line prefetch"),
    12: (0b0_00_1_0_00_10, "4w no-write-allocate"),
    13: (0b0_10_0_0_00_00, "1w stride prefetch"),
}
N_PRESETS = len(PRESETS)


def preset_cfg(pid):
    return PRESETS.get(pid, PRESETS[0])[0]


def decode(cfg):
    ways = cfg & 3
    return dict(ways=ways, repl=(cfg >> 2) & 3, wt=(cfg >> 4) & 1, nwa=(cfg >> 5) & 1,
                pf=(cfg >> 6) & 3, bypass=(cfg >> 8) & 1,
                mask=(1 if ways == 0 else 3 if ways == 1 else 15),
                n=(1 if ways == 0 else 2 if ways == 1 else 4),
                wmask2=(0 if ways == 0 else 1 if ways == 1 else 3))


DEC = {c: decode(c) for c in range(512)}

# 8-bit LFSR of the RTL: next = {l[6:0], l7^l5^l4^l3}
_LFSR_SEQ = []
_l = 0xA5
while True:
    _LFSR_SEQ.append(_l)
    _l = ((_l << 1) & 0xFF) | (((_l >> 7) ^ (_l >> 5) ^ (_l >> 4) ^ (_l >> 3)) & 1)
    if _l == 0xA5:
        break
_LFSR_POS = {v: i for i, v in enumerate(_LFSR_SEQ)}
LFSR_N = len(_LFSR_SEQ)


def plru_touch(b, w):
    if w < 2:
        return (b & 0b100) | ((0 if w & 1 else 1) << 1) | 1
    return ((0 if w & 1 else 1) << 2) | (b & 0b010)


def sx8(v):
    v &= 0xFF
    return v - 256 if v & 0x80 else v


# ---------------------------------------------------------------- tuner
class Tuner:
    """Mirror of workload_tuner.v (features, UMON, hysteresis)."""

    def __init__(self, decide=None):
        self.decide = decide or (lambda f: 0)
        self.s_tag = [[0] * 4 for _ in range(NUM_SETS)]
        self.s_val = [[False] * 4 for _ in range(NUM_SETS)]
        self.s_age = [[0, 1, 2, 3] for _ in range(NUM_SETS)]
        self.n_acc = 0
        self.c = dict(h0=0, h01=0, h4=0, seq=0, strd=0, newl=0, wr=0, wmiss=0)
        self.prev_line = 0
        self.prev_delta = 0
        self.preset = 0
        self.cand = 0
        self.cand_cnt = 0
        self.windows = 0
        self.changes = 0
        self.last_features = None
        self.pending = None         # features waiting for the decision stage
        self.wcap = 2               # way cap: 0 = 1 way, 1 = 2 ways, 2 = 4 ways
        self.e1 = 512               # smoothed extra misses (1/16 units), start high
        self.e2 = 512

    def event(self, line, we, auto):
        """One access event (ev_valid). Returns features dict at window end."""
        st = line & (NUM_SETS - 1)
        tg = (line >> SET_BITS) & 0xFF
        hv = [self.s_val[st][w] and self.s_tag[st][w] == tg for w in range(4)]
        hit = any(hv)
        hway = 3 if hv[3] else 2 if hv[2] else 1 if hv[1] else 0
        ages = self.s_age[st]
        pos = ages[hway]
        vway = 0 if ages[0] == 3 else 1 if ages[1] == 3 else 2 if ages[2] == 3 else 3
        way = hway if hit else vway
        ref = pos if hit else 3
        new_ages = ages[:]
        for j in range(4):
            if j == way:
                new_ages[j] = 0
            elif ages[j] < ref:
                new_ages[j] = ages[j] + 1
        self.s_age[st] = new_ages
        if not hit:
            self.s_tag[st][vway] = tg
            self.s_val[st][vway] = True

        d = (line - self.prev_line) & 0xFFFFFFF
        new_line = line != self.prev_line
        is_seq = new_line and d == 1
        d_small = (d >> 7) == 0 or (d >> 7) == (0xFFFFFFF >> 7)
        is_strd = new_line and not is_seq and d_small and (d & 0xFF) == self.prev_delta
        c = self.c
        n = dict(h0=c["h0"] + (hit and pos == 0), h01=c["h01"] + (hit and pos <= 1),
                 h4=c["h4"] + hit, seq=c["seq"] + is_seq, strd=c["strd"] + is_strd,
                 newl=c["newl"] + new_line, wr=c["wr"] + bool(we),
                 wmiss=c["wmiss"] + (bool(we) and not hit))
        self.prev_line = line
        if new_line:
            self.prev_delta = d & 0xFF
        feats = None
        if self.n_acc == WINDOW - 1:
            feats = features_from_counts(n)
            self.last_features = feats
            self.n_acc = 0
            self.c = dict.fromkeys(c, 0)
            self.windows += 1
            if auto:
                self.pending = feats
        else:
            self.n_acc += 1
            self.c = {k: int(v) for k, v in n.items()}
        return feats

    def apply_pending(self):
        """Decision + hysteresis stage (one cycle after the window end)."""
        if self.pending is None:
            return
        pick = self.decide(self.pending)
        f = self.pending
        self.pending = None
        if WS_ON:
            x1 = f["m1"] - f["m4"]
            x2 = f["m2"] - f["m4"]
            e1 = min(WS_EMAX, self.e1 - (self.e1 >> 3) + 2 * x1)
            e2 = min(WS_EMAX, self.e2 - (self.e2 >> 3) + 2 * x2)
            self.e1, self.e2 = e1, e2
            g1 = e1 > WS_HI or x1 >= WS_FAST       # 1 way is not enough
            g2 = e2 > WS_HI or x2 >= WS_FAST       # 2 ways are not enough
            cap = self.wcap
            if cap == 0:
                if g1:
                    cap = 2 if g2 else 1
            elif cap == 1:
                if g2:
                    cap = 2
                elif e1 <= WS_LO:
                    cap = 0
            else:
                if e1 <= WS_LO:
                    cap = 0
                elif e2 <= WS_LO:
                    cap = 1
            if cap != self.wcap:
                self.wcap = cap
                self.changes += 1
        if pick == self.preset:
            self.cand_cnt = 0
        elif pick == self.cand and self.cand_cnt + 1 >= HYST:
            self.preset = pick
            self.cand_cnt = 0
            self.changes += 1
        elif pick == self.cand:
            self.cand_cnt += 1
        else:
            self.cand = pick
            self.cand_cnt = 1
            if HYST <= 1:
                self.preset = pick
                self.cand_cnt = 0
                self.changes += 1


FEATURES = ["m1", "m2", "m4", "seq", "strd", "newl", "wr", "wmiss"]


def features_from_counts(n):
    return dict(m1=WINDOW - n["h0"], m2=WINDOW - n["h01"], m4=WINDOW - n["h4"],
                seq=int(n["seq"]), strd=int(n["strd"]), newl=int(n["newl"]),
                wr=int(n["wr"]), wmiss=int(n["wmiss"]))


# ---------------------------------------------------------------- system
class System:
    """Cache + memory + tuner + testbench CPU driver, stepped per cycle."""

    def __init__(self, mode=0, man_cfg=CFG_RESET, decide=None):
        self.mode = mode            # 0 baseline, 1 auto, 2 manual
        self.man_cfg = man_cfg
        self.tuner = Tuner(decide)
        self.cyc = 0
        # cache registers
        self.state = IDLE
        self.mreq = False
        self.mreq_we = False
        self.mreq_word = False
        self.req_line = 0
        self.req_we = False
        self.victim = 0
        self.alloc_install = True
        self.cur_miss = False
        self.cur_wb = False
        self.bip_cnt = 0
        self.lfsr = 0xA5
        self.wr_busy = False
        self.pf_busy = False
        self.pf_buf_valid = False
        self.pf_line = 0
        self.buf_match_q = False
        self.buf_fill_q = False
        self.last_miss_line = 0
        self.last_delta = 0
        self.lb_valid = False
        self.lb_match_q = False
        self.lb_line = 0
        self.pend_valid = False
        self.pend_we = False
        self.pend_line = 0
        self.fl_set = 0
        self.fl_way = 0
        self.cfg_active = CFG_RESET
        self.cfg_pending = CFG_RESET
        self.tag = [[0] * 4 for _ in range(NUM_SETS)]
        self.valid = [[False] * 4 for _ in range(NUM_SETS)]
        self.dirty = [[False] * 4 for _ in range(NUM_SETS)]
        self.plru = [0] * NUM_SETS
        self.fifo = [0] * NUM_SETS
        # memory registers
        self.m_busy = False
        self.m_cnt = 0
        self.m_resp = False
        # tuner pipeline
        self.ev_q = None            # registered event (line, we)
        self.tcfg = CFG_RESET       # tuner cfg output register
        # testbench driver
        self.tb_phase = "issue"     # "issue": waiting to send; "resp": waiting response
        self.tb_check_from = 2      # 2 cycles pass between reset release and the first access
        self.tb_req_cycle = None
        self.trace = None
        self.tb_idx = 0
        # statistics
        self.line_ops = 0
        self.word_ops = 0
        self.wayc = 0
        self.probes = 0
        self.hits = 0
        self.misses = 0
        self.wbs = 0
        self.done = []              # per access: (resp cycle, line_ops, word_ops, wayc, probes)
        self.window_feats = []      # (access index at window end, features)

    # ------------------------------------------------------------ helpers
    def clone(self):
        """Deep copy of the machine state, without the (long) history lists."""
        done, wf, dec = self.done, self.window_feats, self.tuner.decide
        self.done, self.window_feats = done[-1:], []
        self.tuner.decide = None
        try:
            c = copy.deepcopy(self)
        finally:
            self.done, self.window_feats, self.tuner.decide = done, wf, dec
        c.tuner.decide = dec
        return c

    def energy_now(self):
        return (E_PROBE * self.probes + E_LINE * self.line_ops + E_WORD * self.word_ops
                + E_LEAK * self.wayc)

    def tuner_cfg_next(self):
        if self.mode & 1:
            c = preset_cfg(self.tuner.preset)
            if WS_ON and ((c >> 2) & 3) == 0:
                w = min(c & 3 if (c & 3) < 2 else 2, self.tuner.wcap)
                c = (c & ~3) | w
            return c
        if self.mode == 2:
            return self.man_cfg
        return preset_cfg(0)

    # ------------------------------------------------------------ one cycle
    def step(self, req_valid, req_we, req_line):
        D = DEC[self.cfg_active]
        mask, wm2 = D["mask"], D["wmask2"]
        st = self.state
        mem_resp = self.m_resp
        mem_free = not self.pf_busy and not self.wr_busy
        rl = self.req_line
        rset = rl & (NUM_SETS - 1)
        rtag = rl >> SET_BITS

        resp = False
        hit_done = buf_hit = cmp_miss = nwa_post = False
        cache_hit = False
        hit_way = 0
        lb_hit = pfb_hit = False
        victim_sel = 0
        victim_dirty = False
        pf_can_issue = False
        pf_target = 0
        delta = 0
        if st == CMP:
            tagr, valr = self.tag[rset], self.valid[rset]
            hv = [(mask >> w) & 1 and valr[w] and tagr[w] == rtag for w in range(4)]
            cache_hit = any(hv)
            hit_way = 3 if hv[3] else 2 if hv[2] else 1 if hv[1] else 0
            wt_hit = cache_hit and self.req_we and D["wt"]
            hit_go = cache_hit and not (wt_hit and not mem_free)
            lb_hit = self.lb_valid and self.lb_match_q
            pfb_hit = (not self.pf_busy) and self.pf_buf_valid and self.buf_match_q and not lb_hit
            buf_hit = (not cache_hit) and (not self.req_we) and (lb_hit or pfb_hit)
            cmp_miss = (not cache_hit) and mem_free and not buf_hit
            nwa_post = cmp_miss and self.req_we and D["nwa"]
            hit_done = hit_go
            resp = hit_done or buf_hit or nwa_post
        elif st == ALLOC:
            resp = mem_resp

        if st in (CMP, ALLOC):
            # victim selection and prefetch target (used in CMP and ALLOC)
            valr = self.valid[rset]
            inv = [(mask >> w) & 1 and not valr[w] for w in range(4)]
            pl = self.plru[rset]
            if D["ways"] == 0:
                plru_v = 0
            elif D["ways"] == 1:
                plru_v = (pl >> 1) & 1
            else:
                plru_v = (3 if (pl >> 2) & 1 else 2) if pl & 1 else (1 if (pl >> 1) & 1 else 0)
            if D["repl"] == 1:
                pol = self.fifo[rset] & wm2
            elif D["repl"] == 2:
                pol = self.lfsr & 3 & wm2
            else:
                pol = plru_v
            victim_sel = 0 if inv[0] else 1 if inv[1] else 2 if inv[2] else 3 if inv[3] else pol
            victim_dirty = valr[victim_sel] and self.dirty[rset][victim_sel]
            delta = (rl - self.last_miss_line) & 0xFFFFFFF
            d_small = (delta >> 7) == 0 or (delta >> 7) == (0xFFFFFFF >> 7)
            stride_ok = d_small and (delta & 0xFF) == self.last_delta and self.last_delta != 0
            if D["pf"] == 2:
                pf_target = (rl + sx8(self.last_delta)) & 0xFFFFFFF
            else:
                pf_target = (rl + 1) & 0xFFFFFFF
            pf_want = D["pf"] in (1, 3) or (D["pf"] == 2 and stride_ok)
            if pf_want and mem_free:
                ts = pf_target & (NUM_SETS - 1)
                tt = (pf_target >> SET_BITS) & 0xFF
                present = any((mask >> w) & 1 and self.valid[ts][w] and (self.tag[ts][w] & 0xFF) == tt
                              for w in range(4))
                pf_can_issue = not present

        # ---- statistics sampled this cycle
        mem_op_line = mem_resp and not self.wr_busy
        mem_op_word = mem_resp and self.wr_busy
        self.line_ops += mem_op_line
        self.word_ops += mem_op_word
        self.wayc += D["n"]
        if st == CMP and (hit_done or buf_hit):
            self.hits += 1
        if cmp_miss:
            self.misses += 1
        if st == WB and mem_resp:
            self.wbs += 1
        ev = (rl, self.req_we) if resp else None
        if resp:
            self.probes += D["n"]

        # ---------------------------------------------------- next state
        n_state = st
        nxt_mreq = self.mreq
        # tuner cfg register samples the preset before this edge's update
        tcfg_next = self.tuner_cfg_next()
        self.tuner.apply_pending()
        # tuner (registered event from last cycle is processed at this edge)
        if self.ev_q is not None:
            feats = self.tuner.event(self.ev_q[0], self.ev_q[1], bool(self.mode & 1))
            if feats is not None:
                self.window_feats.append((len(self.done), feats))

        self.lfsr = ((self.lfsr << 1) & 0xFF) | (((self.lfsr >> 7) ^ (self.lfsr >> 5) ^ (self.lfsr >> 4) ^ (self.lfsr >> 3)) & 1)
        buf_fill_q = self.buf_fill_q
        self.buf_fill_q = False

        if mem_resp and self.pf_busy:
            self.pf_busy = False
            self.pf_buf_valid = True
        if mem_resp and self.wr_busy:
            self.wr_busy = False

        if req_valid and st in (FLUSH, FLUSH_WAIT):
            self.pend_valid, self.pend_we, self.pend_line = True, req_we, req_line

        def touch(s, w):
            self.plru[s] = plru_touch(self.plru[s], w)

        if st == IDLE:
            nxt_mreq = False
            if buf_fill_q:
                v = self.victim
                self.tag[rset][v] = rtag
                self.valid[rset][v] = True
                self.dirty[rset][v] = False
                if D["repl"] != 3 or self.bip_cnt == 0:
                    touch(rset, v)
                if D["repl"] == 1:
                    self.fifo[rset] = (self.fifo[rset] + 1) & wm2
                self.bip_cnt = (self.bip_cnt + 1) & 7
            if req_valid or self.pend_valid:
                if self.pend_valid:
                    line, we = self.pend_line, self.pend_we
                else:
                    line, we = req_line, req_we
                self.req_line, self.req_we = line, we
                self.buf_match_q = line == self.pf_line
                self.lb_match_q = line == self.lb_line
                self.pend_valid = False
                self.cur_miss = self.cur_wb = False
                n_state = CMP
            elif self.tcfg != self.cfg_active and mem_free and not buf_fill_q:
                self.pf_buf_valid = False
                self.lb_valid = False
                cmask = DEC[self.tcfg]["mask"]
                if mask & ~cmask & 15:
                    self.cfg_pending = self.tcfg
                    self.fl_set = self.fl_way = 0
                    n_state = FLUSH
                else:
                    self.cfg_active = self.tcfg
        elif st == CMP:
            if hit_done:
                touch(rset, hit_way)
                if self.req_we:
                    if D["wt"]:
                        nxt_mreq, self.mreq_we, self.mreq_word = True, True, True
                        self.wr_busy = True
                    else:
                        self.dirty[rset][hit_way] = True
                n_state = IDLE
            elif buf_hit and lb_hit:
                n_state = IDLE
            elif buf_hit:
                self.pf_buf_valid = False
                self.victim = victim_sel
                self.buf_fill_q = (not D["bypass"]) and not victim_dirty
                if D["bypass"] or victim_dirty:
                    self.lb_valid, self.lb_line = True, rl
                self.last_miss_line = rl
                self.last_delta = delta & 0xFF
                if pf_can_issue:
                    nxt_mreq, self.mreq_we, self.mreq_word = True, False, False
                    self.pf_line = pf_target
                    self.pf_busy = True
                n_state = IDLE
            elif cmp_miss:
                self.pf_buf_valid = False
                self.lb_valid = False
                self.cur_miss = True
                nxt_mreq = True
                if nwa_post:
                    self.mreq_we, self.mreq_word = True, True
                    self.wr_busy = True
                    n_state = IDLE
                elif not self.req_we and D["bypass"]:
                    self.alloc_install = False
                    self.mreq_we, self.mreq_word = False, False
                    n_state = ALLOC
                else:
                    self.alloc_install = True
                    self.victim = victim_sel
                    self.mreq_word = False
                    if victim_dirty:
                        self.cur_wb = True
                        self.mreq_we = True
                        n_state = WB
                    else:
                        self.mreq_we = False
                        n_state = ALLOC
        elif st == WB:
            nxt_mreq = False
            if mem_resp:
                self.dirty[rset][self.victim] = False
                nxt_mreq, self.mreq_we = True, False
                n_state = ALLOC
        elif st == ALLOC:
            nxt_mreq = False
            if mem_resp:
                if self.alloc_install:
                    v = self.victim
                    self.tag[rset][v] = rtag
                    self.valid[rset][v] = True
                    self.dirty[rset][v] = bool(self.req_we and not D["wt"])
                    if D["repl"] != 3 or self.bip_cnt == 0:
                        touch(rset, v)
                    if D["repl"] == 1:
                        self.fifo[rset] = (self.fifo[rset] + 1) & wm2
                    self.bip_cnt = (self.bip_cnt + 1) & 7
                else:
                    self.lb_valid, self.lb_line = True, rl
                self.last_miss_line = rl
                self.last_delta = delta & 0xFF
                if self.req_we and D["wt"]:
                    nxt_mreq, self.mreq_we, self.mreq_word = True, True, True
                    self.wr_busy = True
                elif pf_can_issue:
                    nxt_mreq, self.mreq_we, self.mreq_word = True, False, False
                    self.pf_line = pf_target
                    self.pf_busy = True
                n_state = IDLE
        elif st == FLUSH:
            nxt_mreq = False
            nmask = DEC[self.cfg_pending]["mask"]
            s, w = self.fl_set, self.fl_way
            target = (not (nmask >> w) & 1) and (mask >> w) & 1
            if target and self.valid[s][w] and self.dirty[s][w]:
                nxt_mreq, self.mreq_we, self.mreq_word = True, True, False
                n_state = FLUSH_WAIT
            else:
                if target:
                    self.valid[s][w] = False
                if s == NUM_SETS - 1 and w == 3:
                    self.cfg_active = self.cfg_pending
                    n_state = IDLE
                else:
                    self.fl_way = (w + 1) & 3
                    if w == 3:
                        self.fl_set = s + 1
        elif st == FLUSH_WAIT:
            nxt_mreq = False
            if mem_resp:
                self.dirty[self.fl_set][self.fl_way] = False
                n_state = FLUSH

        # ---- memory
        m_resp_next = False
        if not self.m_busy:
            if self.mreq:
                self.m_busy = True
                self.m_cnt = MEM_LATENCY - 1
        else:
            if self.m_cnt > 0:
                self.m_cnt -= 1
            else:
                self.m_busy = False
                m_resp_next = True
        self.m_resp = m_resp_next

        self.mreq = nxt_mreq
        self.state = n_state
        self.ev_q = ev
        self.tcfg = tcfg_next
        self.cyc += 1
        return resp

    # ------------------------------------------------------------ driver
    def run(self, trace, max_acc=None, record=True):
        """Replay accesses [(we, line), ...] with the testbench's timing."""
        n = len(trace) if max_acc is None else min(len(trace), self.tb_idx + max_acc)
        while self.tb_idx < n:
            c = self.cyc
            req_valid = False
            we = False
            line = 0
            if self.tb_phase == "issue" and self.tb_req_cycle == c:
                we, line = trace[self.tb_idx]
                req_valid = True
            stall = self.state != IDLE
            if self.tb_phase == "issue" and self.tb_req_cycle is None and c >= self.tb_check_from and not stall:
                self.tb_req_cycle = c + 1
            # fast-forward cycles spent waiting for memory
            if (not req_valid and self.state in (WB, ALLOC, FLUSH_WAIT) and self.m_busy
                    and self.m_cnt > 1 and self.ev_q is None and not self.mreq
                    and self.tcfg == self.tuner_cfg_next() and self.tuner.pending is None
                    and not self.m_resp):
                k = self.m_cnt - 1
                self.m_cnt -= k
                self.wayc += DEC[self.cfg_active]["n"] * k
                self.lfsr = _LFSR_SEQ[(_LFSR_POS[self.lfsr] + k) % LFSR_N]
                self.cyc += k
                continue
            resp = self.step(req_valid, we, line)
            if req_valid:
                self.tb_phase = "resp"
            elif self.tb_phase == "resp" and resp:
                if record:
                    self.done.append((c, self.line_ops, self.word_ops, self.wayc, self.probes))
                self.tb_idx += 1
                self.tb_phase = "issue"
                self.tb_req_cycle = None
                self.tb_check_from = c + 1
        return self


def addr_trace(rows):
    """[(we, byte_addr)] -> [(we, line)]"""
    return [(bool(we), a >> 4) for we, a in rows]


def cost_between(done, i0, i1, t0=None, e0=None):
    """cycles and energy between access i0-1 completion and access i1-1 completion"""
    c1, l1, w1, y1, p1 = done[i1 - 1]
    if i0 == 0:
        c0 = l0 = w0 = y0 = p0 = 0
    else:
        c0, l0, w0, y0, p0 = done[i0 - 1]
    cyc = c1 - c0
    en = E_PROBE * (p1 - p0) + E_LINE * (l1 - l0) + E_WORD * (w1 - w0) + E_LEAK * (y1 - y0)
    return cyc, en
