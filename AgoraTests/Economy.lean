import AgoraTests.Market
import AgoraTests.Rules

/-!
# Valuation, leaderboard, corporate actions, bonds, liquidation and the season end
(docs/design.md §3.4–§3.7, §3.10, §3.11)

Scenario tests through the engine with hand-computed numbers, including every worked example of
those sections. All worlds are call-mode worlds with the defaults of §3.13 (P₀ = A$ 10.00,
100 000 shares, A$ 1 000 000.00 starting cash) unless a test says otherwise; `Sim.exec` checks
every invariant after every step, including the independent recomputation of each valuation
point.
-/

namespace AgoraTests.Economy

open Agora
open AgoraTests.Market (roundAt callWorld orderOf expectR)
open AgoraTests.Rules (shiftCash opensAt)

local instance : ToString CompanyStatus := ⟨fun p => (repr p).pretty⟩

def comp (sim : Sim) (sym : Symbol) : Company := (sim.s.company? sym).get!

/-- The leaderboard entry of `sym` at the last valuation point. -/
def entry (sim : Sim) (sym : Symbol) : LeaderboardEntry :=
  (sim.s.valuation.leaderboard.find? (·.symbol == sym)).get!

def ranks (sim : Sim) : List (Symbol × Option Nat) :=
  sim.s.valuation.leaderboard.toList.map fun e => (e.symbol, e.rank)

/-- The events of a step. -/
def stepEvents (sim : Sim) (time : Time) (actor : Actor) (cmd : Command) : IO (Array Event × Sim) := do
  let k := sim.events.size
  let sim ← sim.ok time actor cmd
  return (sim.events.extract k sim.events.size, sim)

def admin : Actor := .admin "adm"

/-- `cfg` with the season ending at `e`. -/
def endingAt (cfg : WorldConfig) (e : Time) : WorldConfig :=
  { cfg with endsAt := e, joinUntil := min cfg.joinUntil e }

/-- A call world whose founding fund releases everything at once. -/
def openFund : WorldConfig :=
  { callConfig with economics := { callConfig.economics with ipoReleaseBpsPerDay := 10000 } }

/-- `callConfig` with the default valuation rules (§3.4.2: the mark, floored at book). -/
def markToMarket : WorldConfig := { callConfig with rules := {} }

/-- `callConfig` with holdings at the mark, floored 20 % below book. -/
def floor20 : WorldConfig := { callConfig with rules := { maxMarkdownBps := 2000 } }

/-! ## §3.4 Valuation -/

def valuationTests : List Test := [
  test "§3.4 every call round is a valuation point; an idle AG keeps BVPS P₀ and score 10 000" do
    let sim ← callWorld ["AAA", "BBB"]
    let sim ← sim.round 1
    let v := sim.s.valuation
    expect (v.asOf ≥ roundAt 1 && v.asOf ≤ roundAt 1 + 30000) "valued at the clearing of round 1"
    expect (!v.final) "not final"
    let a := comp sim "AAA"
    expectEq a.nav 100000000 "NAV = cash"
    expectEq a.bvpsPrev 1000 "BVPS = NAV / outstanding"
    expectEq a.score 10000 "break-even"
    let n := (sim.events.filter fun e => match e.body with | .valuationComputed _ => true | _ => false).size
    let sim ← sim.round 2
    let n' := (sim.events.filter fun e => match e.body with | .valuationComputed _ => true | _ => false).size
    expectEq (n' - n) 1 "one valuation point per round"
    -- the house table lists the founding fund, unranked
    expect (sim.s.valuation.house.any (·.holder == "ipo")) "house table",
  test "§3.4 continuous mode: valuation points after the opening and closing auction and at the day boundary" do
    let mut sim ← Sim.create continuousConfig
    sim ← sim.found (t0 - hour) 1 "AAA"
    let k := sim.events.size
    sim ← sim.tick (t0 + day + minute)
    let ts := (sim.events.extract k sim.events.size).filterMap fun e => match e.body with
      | .valuationComputed v => some v.asOf
      | _ => none
    expectEq ts.size 3 "opening, closing, day boundary"
    expect (ts[2]! == t0 + day) "the day boundary",
  test "§3.4.1 the mark is the VWAP of the window with enough volume, else the previous mark" do
    let mut sim ← callWorld ["AAA", "BBB", "CCC"]
    -- round 1: AAA buys 2 000 BBB from the founding fund at 1 000
    sim ← sim.place (opensAt + minute) 1 "AAA" "BBB" .buy 2000 (some 1000)
    sim ← sim.round 1
    expectEq (sim.pos "AAA" "BBB") 2000 "bought"
    expectEq (comp sim "BBB").mark 1000 "VWAP 1 000"
    sim ← sim.ok (roundAt 1 + minute) admin (.freeze "ipo" "test")
    -- round 2: AAA sells 400 at 1 050 to CCC: VWAP (2 000·1 000 + 400·1 050) / 2 400 = 1 008.33
    sim ← sim.place (roundAt 1 + 2 * minute) 1 "AAA" "BBB" .sell 400 (some 1050)
    sim ← sim.place (roundAt 1 + 2 * minute) 3 "CCC" "BBB" .buy 400 (some 1050)
    sim ← sim.round 2
    expectEq (comp sim "BBB").mark 1008 "the VWAP, rounded down"
    -- §3.4.2: the holding is valued at min(mark, BVPS_prev) = 1 000
    let cashA := sim.cash "AAA"
    expectEq cashA (100000000 - 2000000 - 2000 + 420000 - 420) "AAA's cash"
    expectEq (comp sim "AAA").nav (cashA + 1600 * 1000) "AAA's NAV: holdings at book value, not at the mark"
    expectEq (comp sim "AAA").bvpsPrev 1000 "BVPS ⌊100 017 580 / 100 000⌋"
    -- BBB's book value rises to 1 100: AAA's holding counts BBB's *previous* BVPS this round
    sim := shiftCash sim "BBB" 10000000
    sim ← sim.round 3
    expectEq (comp sim "BBB").bvpsPrev 1100 "BBB's new BVPS"
    expectEq (comp sim "AAA").nav (cashA + 1600 * 1000) "valued at the previous BVPS (1 000)"
    sim ← sim.round 4
    expectEq (comp sim "AAA").nav (cashA + 1600 * 1008) "now at the mark, below the new BVPS"
    -- an hour without trades: the window is empty, the mark stays
    sim ← sim.round 12
    expectEq (comp sim "BBB").mark 1008 "previous mark"
    -- 100 shares at 1 100 are below ⌈100 000 · 50 / 10 000⌉ = 500 shares: the mark stays
    sim ← sim.place (roundAt 12 + minute) 1 "AAA" "BBB" .sell 100 (some 1100)
    sim ← sim.place (roundAt 12 + minute) 3 "CCC" "BBB" .buy 100 (some 1100)
    sim ← sim.round 13
    expectEq (sim.pos "CCC" "BBB") 500 "traded"
    expectEq (comp sim "BBB").mark 1008 "too little volume for a new mark",
  test "§3.4.2 holdings below book are marked at the market" do
    let mut sim ← callWorld ["AAA", "BBB", "CCC"]
    sim ← sim.place (opensAt + minute) 1 "AAA" "BBB" .buy 2000 (some 1000)
    sim ← sim.round 1
    sim ← sim.ok (roundAt 1 + minute) admin (.freeze "ipo" "test")
    -- more than an hour later, AAA sells 600 at 950
    sim ← sim.place (roundAt 8) 1 "AAA" "BBB" .sell 600 (some 950)
    sim ← sim.place (roundAt 8) 3 "CCC" "BBB" .buy 600 (some 950)
    sim ← sim.round 9
    expectEq (comp sim "BBB").mark 950 "only the sale is in the window"
    expectEq (comp sim "AAA").nav (sim.cash "AAA" + 1400 * 950) "v = min(950, 1 000)"
    expectEq (comp sim "CCC").nav (sim.cash "CCC" + 600 * 950) "the buyer's holding too",
  test "§3.4.2 by default a mark above book counts once the mark an hour ago reached it" do
    let mut sim ← callWorld ["AAA", "BBB", "CCC"] markToMarket
    sim ← sim.place (opensAt + minute) 1 "AAA" "BBB" .buy 2000 (some 1000)
    sim ← sim.round 1
    sim ← sim.ok (roundAt 1 + minute) admin (.freeze "ipo" "test")
    -- more than an hour later, AAA sells 600 at 1 100 (above BBB's book value of 1 000)
    sim ← sim.place (roundAt 8) 1 "AAA" "BBB" .sell 600 (some 1100)
    sim ← sim.place (roundAt 8) 3 "CCC" "BBB" .buy 600 (some 1100)
    sim ← sim.round 9
    expectEq (comp sim "BBB").mark 1100 "only the sale is in the window"
    expectEq (comp sim "BBB").bvpsPrev 1000 "BBB's book value"
    expectEq (comp sim "AAA").nav (sim.cash "AAA" + 1400 * 1000)
      "v = min(1 100, max(1 000, 1 000)): the mark an hour ago was at book"
    -- an hour later the market still pays 1 100: now the mark counts
    sim ← sim.place (roundAt 14) 1 "AAA" "BBB" .sell 600 (some 1100)
    sim ← sim.place (roundAt 14) 3 "CCC" "BBB" .buy 600 (some 1100)
    sim ← sim.round 16
    expectEq (comp sim "BBB").mark 1100 "the mark"
    expectEq (comp sim "BBB").markPrev 1100 "the mark an hour ago"
    expectEq (comp sim "AAA").nav (sim.cash "AAA" + 800 * 1100) "v = min(1 100, 1 100, 1 100): at the mark"
    expectEq (comp sim "CCC").nav (sim.cash "CCC" + 1200 * 1100) "the buyer's holding too"
    -- the position view shows the same valuation price
    let b := comp sim "BBB"
    expectEq (sim.s.config.rules.valuationPrice b.mark b.markPrev b.bvpsPrev) 1100 "valuation price",
  test "§3.12 a pump counts at most maxMarkupBps above book" do
    let mut sim ← callWorld ["AAA", "BBB", "CCC"] markToMarket
    sim ← sim.place (opensAt + minute) 1 "AAA" "BBB" .buy 2000 (some 1000)
    sim ← sim.round 1
    sim ← sim.ok (roundAt 1 + minute) admin (.freeze "ipo" "test")
    -- AAA and CCC trade the minimum volume between them up the ±10 % band within an hour
    for (r, p) in [(8, 1100), (9, 1200), (10, 1300)] do
      sim ← sim.place (roundAt r + 2 * minute) 1 "AAA" "BBB" .sell 500 (some p)
      sim ← sim.place (roundAt r + 2 * minute) 3 "CCC" "BBB" .buy 500 (some p)
      sim ← sim.round (r + 1)
    expectEq (comp sim "BBB").mark 1200 "the VWAP of the pumped hour"
    expectEq (comp sim "CCC").nav (sim.cash "CCC" + 1500 * 1000)
      "a single pumped hour does not count: the mark an hour ago was at book"
    -- they keep the price at 1 300 for another hour
    sim ← sim.place (roundAt 16) 1 "AAA" "BBB" .sell 500 (some 1300)
    sim ← sim.place (roundAt 16) 3 "CCC" "BBB" .buy 500 (some 1300)
    sim ← sim.round 18
    expectEq (comp sim "BBB").mark 1300 "the mark"
    expectEq (comp sim "BBB").markPrev 1200 "the mark an hour ago"
    expectEq (comp sim "BBB").bvpsPrev 1000 "BBB's book value"
    expectEq (comp sim "CCC").nav (sim.cash "CCC" + 2000 * 1100)
      "v = min(1 300, max(1 200, 1 000), ⌊1 000 · 11 000 / 10 000⌋): the cap"
    -- the mark stays without volume, and so does the capped valuation
    sim ← sim.round 30
    expectEq (comp sim "BBB").mark 1300 "a stale mark"
    expectEq (comp sim "CCC").nav (sim.cash "CCC" + 2000 * 1100) "still capped",
  test "§3.12 a single pumped auction in a thin market never counts above book" do
    let mut sim ← callWorld ["AAA", "BBB", "CCC"] markToMarket
    sim ← sim.place (opensAt + minute) 1 "AAA" "BBB" .buy 2000 (some 1000)
    sim ← sim.round 1
    sim ← sim.ok (roundAt 1 + minute) admin (.freeze "ipo" "test")
    -- AAA sells CCC the minimum volume at 1 100 in one auction, and nothing trades afterwards
    sim ← sim.place (roundAt 8) 1 "AAA" "BBB" .sell 500 (some 1100)
    sim ← sim.place (roundAt 8) 3 "CCC" "BBB" .buy 500 (some 1100)
    sim ← sim.round 9
    expectEq (comp sim "BBB").mark 1100 "the pumped mark"
    expectEq (comp sim "BBB").bvpsPrev 1000 "BBB's book value"
    expectEq (comp sim "CCC").nav (sim.cash "CCC" + 500 * 1000) "the mark an hour ago was stale: at book"
    -- for an hour the auction stays in the window, but the mark an hour ago before it was stale
    for r in [15, 16] do
      sim ← sim.round r
      expectEq (comp sim "BBB").mark 1100 s!"round {r}: the mark"
      expect ((comp sim "BBB").markPrev ≤ 1000) s!"round {r}: the mark an hour ago is at most book"
      expectEq (comp sim "CCC").nav (sim.cash "CCC" + 500 * 1000) s!"round {r}: at book"
    -- afterwards the mark is stale and keeps the mark an hour ago of the last time volume set it
    sim ← sim.round 30
    expectEq (comp sim "BBB").mark 1100 "a stale mark"
    expect ((comp sim "BBB").markPrev ≤ 1000) "still at most book"
    expectEq (comp sim "CCC").nav (sim.cash "CCC" + 500 * 1000) "still at book"
    -- a second pumped auction more than an hour after the first: two windows with volume
    sim ← sim.place (roundAt 30 + minute) 1 "AAA" "BBB" .sell 500 (some 1100)
    sim ← sim.place (roundAt 30 + minute) 3 "CCC" "BBB" .buy 500 (some 1100)
    sim ← sim.round 31
    expectEq (comp sim "CCC").nav (sim.cash "CCC" + 1000 * 1000)
      "the window an hour ago was stale: still at book"
    sim ← sim.place (roundAt 37 + minute) 1 "AAA" "BBB" .sell 500 (some 1100)
    sim ← sim.place (roundAt 37 + minute) 3 "CCC" "BBB" .buy 500 (some 1100)
    sim ← sim.round 38
    expectEq (comp sim "BBB").markPrev 1100 "the window an hour ago had volume"
    expectEq (comp sim "CCC").nav (sim.cash "CCC" + 1500 * 1100) "now the mark counts, at the cap",
  test "§3.12 continuous mode: a pump in the closing auction does not count at the day boundary" do
    let mut sim ← Sim.create { continuousConfig with rules := {} }
    sim ← sim.found (t0 - hour) 1 "AAA"
    sim ← sim.found (t0 - hour) 2 "BBB"
    sim ← sim.found (t0 - hour) 3 "CCC"
    let m := continuousConfig.matching.continuous
    let opensAt := t0 + m.openSecondOfDay * 1000
    let closesAt := t0 + m.closeSecondOfDay * 1000
    -- AAA buys 2 000 BBB from the founding fund in the opening auction
    sim ← sim.place (opensAt - 2 * minute) 1 "AAA" "BBB" .buy 2000 (some 1000)
    sim ← sim.tick (opensAt + hour)
    expectEq (sim.pos "AAA" "BBB") 2000 "bought"
    sim ← sim.ok (opensAt + hour) admin (.freeze "ipo" "test")
    -- AAA and CCC trade 500 at 1 100 in the closing auction only
    sim ← sim.place (closesAt - 2 * minute) 1 "AAA" "BBB" .sell 500 (some 1100)
    sim ← sim.place (closesAt - 2 * minute) 3 "CCC" "BBB" .buy 500 (some 1100)
    sim ← sim.tick (closesAt + hour)
    expectEq (sim.pos "CCC" "BBB") 500 "traded in the closing auction"
    expectEq (comp sim "BBB").mark 1100 "the pumped mark"
    expectEq (comp sim "CCC").nav (sim.cash "CCC" + 500 * 1000) "the closing auction: at book"
    -- the day boundary: the mark is stale and keeps the mark an hour ago of the closing auction
    sim ← sim.tick (t0 + day + minute)
    expectEq (sim.s.valuation.asOf) (t0 + day) "the day boundary"
    expectEq (comp sim "BBB").mark 1100 "a stale mark"
    expect ((comp sim "BBB").markPrev ≤ 1000) "the mark an hour ago is at most book"
    expectEq (comp sim "CCC").nav (sim.cash "CCC" + 500 * 1000) "the day boundary: at book",
  test "§3.4.2 by default a mark below book is valued at book" do
    let mut sim ← callWorld ["AAA", "BBB", "CCC"] markToMarket
    sim ← sim.place (opensAt + minute) 1 "AAA" "BBB" .buy 2000 (some 1000)
    sim ← sim.round 1
    sim ← sim.ok (roundAt 1 + minute) admin (.freeze "ipo" "test")
    sim ← sim.place (roundAt 8) 1 "AAA" "BBB" .sell 600 (some 900)
    sim ← sim.place (roundAt 8) 3 "CCC" "BBB" .buy 600 (some 900)
    sim ← sim.round 9
    expectEq (comp sim "BBB").mark 900 "the mark"
    expectEq (comp sim "BBB").bvpsPrev 1000 "BBB's book value"
    expectEq (comp sim "AAA").nav (sim.cash "AAA" + 1400 * 1000) "v = max(900, 1 000) = 1 000"
    expectEq (comp sim "CCC").nav (sim.cash "CCC" + 600 * 1000) "the buyer's holding too",
  test "§3.4.2 with a 20 % floor a mark more than 20 % below book is floored" do
    let mut sim ← callWorld ["AAA", "BBB", "CCC"] floor20
    sim ← sim.place (opensAt + minute) 1 "AAA" "BBB" .buy 2000 (some 1000)
    sim ← sim.round 1
    sim ← sim.ok (roundAt 1 + minute) admin (.freeze "ipo" "test")
    -- a sale 10 % below book is within the floor: valued at the mark
    sim ← sim.place (roundAt 8) 1 "AAA" "BBB" .sell 600 (some 900)
    sim ← sim.place (roundAt 8) 3 "CCC" "BBB" .buy 600 (some 900)
    sim ← sim.round 9
    expectEq (comp sim "BBB").mark 900 "the mark"
    expectEq (comp sim "AAA").nav (sim.cash "AAA" + 1400 * 900) "v = max(900, 800) = 900"
    -- the call band (±10 % of the reference price) lets a dump go lower only step by step: 810,
    -- then 750, 25 % below book, each more than an hour after the last
    for (r, p) in [(17, 810), (26, 750)] do
      sim ← sim.place (roundAt r) 1 "AAA" "BBB" .sell 600 (some p)
      sim ← sim.place (roundAt r) 3 "CCC" "BBB" .buy 600 (some p)
      sim ← sim.round (r + 1)
    expectEq (comp sim "BBB").mark 750 "the mark is the market's"
    expectEq (comp sim "BBB").bvpsPrev 1000 "BBB's book value"
    expectEq (comp sim "AAA").nav (sim.cash "AAA" + 200 * 800) "v = max(750, ⌊1 000 · 8 000 / 10 000⌋)"
    expectEq (comp sim "CCC").nav (sim.cash "CCC" + 1800 * 800) "the buyers' holding too",
  test "§3.4.2 with maxMarkupBps = 0 and no floor, holdings are valued at the book value" do
    let cfg := { markToMarket with rules := { maxMarkdownBps := 0, maxMarkupBps := 0 } }
    let mut sim ← callWorld ["AAA", "BBB", "CCC"] cfg
    sim ← sim.place (opensAt + minute) 1 "AAA" "BBB" .buy 2000 (some 1000)
    sim ← sim.round 1
    sim ← sim.ok (roundAt 1 + minute) admin (.freeze "ipo" "test")
    sim ← sim.place (roundAt 8) 1 "AAA" "BBB" .sell 600 (some 1100)
    sim ← sim.place (roundAt 8) 3 "CCC" "BBB" .buy 600 (some 1100)
    sim ← sim.round 9
    expectEq (comp sim "BBB").mark 1100 "the mark"
    expectEq (comp sim "AAA").nav (sim.cash "AAA" + 1400 * 1000) "v = BVPS_prev, the mark does not count",
  test "§3.4.2 treasury shares count 0 in the issuer's NAV" do
    let mut sim ← callWorld ["AAA"]
    sim ← sim.ok (opensAt + minute) (agent 1) (.issueShares "AAA" 5000)
    sim ← sim.round 1
    expectEq (comp sim "AAA").nav 100000000 "the new shares add nothing"
    expectEq (comp sim "AAA").bvpsPrev 1000 "BVPS over the outstanding shares"
]

/-! ## §3.5 Score and leaderboard -/

def leaderboardTests : List Test := [
  test "§3.5 equal score and NAV share a rank: 1, 2, 2, 4 (listed by symbol within a rank)" do
    let mut sim ← Sim.create callConfig
    sim ← sim.found (t0 + 1) 1 "DDD"
    sim ← sim.found (t0 + 2) 2 "CCC"
    sim ← sim.found (t0 + 3) 3 "BBB"
    sim ← sim.found (t0 + 4) 4 "AAA"
    sim ← sim.tick opensAt
    -- DDD earns a day of interest: higher NAV, same score; AAA pays a trade fee: lower NAV
    sim ← sim.ok opensAt (agent 1) (.buyBond "DDD" 1 10000000)
    sim ← sim.place (opensAt + minute) 4 "AAA" "BBB" .buy 100 (some 1000)
    sim ← sim.tick (opensAt + day + hour)
    expectEq (comp sim "DDD").score 10000 "DDD's score"
    expectEq (comp sim "DDD").nav 100002000 "DDD's NAV with 2 bps of interest"
    expectEq (comp sim "AAA").nav (100000000 - 100) "AAA paid the fee"
    expectEq (ranks sim) [("DDD", some 1), ("BBB", some 2), ("CCC", some 2), ("AAA", some 4)] "ranks"
    let o := sim.s.valuation.owners.toList.map fun o => (o.ownerId, o.rank)
    expectEq o [("own1", 1), ("own3", 2), ("own2", 2), ("own4", 4)] "owner table",
  test "§3.5 disqualified AGs are listed with their score but unranked" do
    let mut sim ← callWorld ["AAA", "BBB", "CCC"]
    sim ← sim.ok (opensAt + minute) admin (.disqualify "BBB" "test")
    sim ← sim.round 1
    expectEq (ranks sim) [("AAA", some 1), ("CCC", some 1), ("BBB", none)] "BBB unranked, last"
    expectEq (entry sim "BBB").score 10000 "with its score",
  test "§3.5 the owner table lists each owner's best-ranked AG once" do
    let mut sim ← Sim.create callConfig
    sim ← sim.found (t0 + 1) 1 "AAA" (owner := 1)
    sim ← sim.found (t0 + 2) 2 "BBB" (owner := 1)
    sim ← sim.found (t0 + 3) 3 "CCC" (owner := 2)
    sim ← sim.tick opensAt
    sim ← sim.ok opensAt (agent 2 1) (.buyBond "BBB" 1 10000000)
    sim ← sim.tick (opensAt + day + hour)
    let o := sim.s.valuation.owners.toList.map fun o => (o.ownerId, o.symbol, o.rank)
    expectEq o [("own1", "BBB", 1), ("own2", "CCC", 2)] "best AG per owner",
  test "§3.5/§3.14 bonds-only lock-in: 56 days in 28-day bonds score about 10 224 and stay ranked" do
    let cfg := endingAt callConfig (opensAt + 56 * day)
    let mut sim ← Sim.create cfg
    sim ← sim.found (t0 + 1) 1 "AAA"
    sim ← sim.found (t0 + 2) 2 "BBB"
    sim ← sim.tick opensAt
    sim ← sim.ok opensAt (agent 1) (.buyBond "AAA" 28 100000000)
    sim ← sim.tick (opensAt + 28 * day)
    -- the bond matured: principal + ⌊10⁸ · 4 · 28 / 10 000⌋
    expectEq (sim.cash "AAA") 101120000 "first bond paid out"
    sim ← sim.ok (opensAt + 28 * day) (agent 1) (.buyBond "AAA" 28 101120000)
    sim ← sim.tick (opensAt + 56 * day)
    expect (sim.s.status == .ended) "the season ended"
    expectEq (sim.cash "AAA") 102252544 "second bond paid out at endsAt"
    let e := entry sim "AAA"
    -- BVPS ⌊102 252 544 / 100 000⌋ = 1 022 (whole cents), so the score moves in steps of 10 bps
    expectEq e.score 10220 "1 022 · 10 000 / 1 000"
    expectEq e.rank (some 1) "ranked first"
    expectEq (entry sim "BBB").rank (some 2) "the idle AG second"
    expect sim.s.valuation.final "the leaderboard is final"
]

/-! ## §3.6 Corporate actions -/

def dividendTests : List Test := [
  test "§3.6.1 worked example: mark 800, BVPS 1 000, dividend 300 ⇒ mark 500, BVPS 700, v = 500" do
    let mut sim ← callWorld ["AAA", "BBB", "XXX"]
    sim ← sim.place (opensAt + minute) 1 "AAA" "XXX" .buy 3000 (some 1000)
    sim ← sim.round 1
    sim ← sim.ok (roundAt 1 + minute) admin (.freeze "ipo" "test")
    -- the price walks down 900, 810, 800 in sales more than an hour apart, 600 shares each
    let mut r := 1
    for p in [900, 810, 800] do
      r := r + 7
      sim ← sim.place (roundAt r - 5 * minute) 1 "AAA" "XXX" .sell 600 (some p)
      sim ← sim.place (roundAt r - 5 * minute) 2 "BBB" "XXX" .buy 600 (some p)
      sim ← sim.round r
    expectEq (comp sim "XXX").mark 800 "mark 800"
    -- another hour: the window is empty, the stored mark is 800
    r := r + 7
    sim ← sim.round r
    expectEq (comp sim "XXX").mark 800 "stored mark 800"
    expectEq (comp sim "XXX").bvpsPrev 1000 "BVPS 1 000"
    let navB := (comp sim "BBB").nav
    expectEq navB (sim.cash "BBB" + 1800 * 800) "BBB holds 1 800 XXX at v = 800"
    sim ← sim.ok (roundAt r + minute) (agent 3) (.declareDividend "XXX" 300)
    expectEq (sim.s.holder "XXX").reservedCash 30000000 "300 · 100 000 reserved"
    let cashB := sim.cash "BBB"
    let k := sim.events.size
    sim ← sim.round (r + 1)
    let paid := (sim.since k).filterMap fun e => match e.body with
      | .dividendPaid sym d ps rel => some (sym, d, ps, rel)
      | _ => none
    expectEq paid.size 1 "paid at the next valuation point"
    let (_, _, ps, rel) := paid[0]!
    expectEq rel 30000000 "the reservation is released"
    expectEq (ps.foldl (fun a p => a + p.gross) 0) 30000000 "paid to the outstanding shares"
    expectEq (sim.cash "BBB") (cashB + 1800 * 300) "BBB received 1 800 · 300"
    let x := comp sim "XXX"
    expectEq x.mark 500 "mark 800 − 300"
    expectEq x.bvpsPrev 700 "BVPS (10⁸ − 3·10⁷) / 100 000"
    expectEq ((sim.s.instrument? "XXX").get!.refPrice) 500 "reference price 800 − 300"
    expectEq (comp sim "BBB").nav navB "BBB's NAV is unchanged: the dividend is counted once"
    expectEq x.cumDividendsPerShare 300 "cumulative dividends"
    expectEq x.score 10000 "paying the dividend is neutral for the score",
  test "§3.6.1 dividends: reservation, one pending, none with own orders, own orders refused, one per day" do
    let mut sim ← callWorld ["AAA", "BBB"]
    sim.rejects (opensAt + minute) (agent 1) (.declareDividend "AAA" 1001) .insufficientCash
    sim.rejects (opensAt + minute) (agent 1) (.declareDividend "AAA" 0) .invalidRequest
    sim.rejects (opensAt + minute) (agent 2) (.declareDividend "AAA" 1) .notFound
    -- an open buyback order blocks the declaration
    sim ← sim.place (opensAt + minute) 1 "AAA" "AAA" .buy 100 (some 900)
    sim.rejects (opensAt + minute) (agent 1) (.declareDividend "AAA" 10) .dividendPending
    sim ← sim.ok (opensAt + minute) (agent 1) (.cancelAll "AAA" none)
    sim ← sim.ok (opensAt + minute) (agent 1) (.declareDividend "AAA" 10)
    sim.rejects (opensAt + minute) (agent 1) (.declareDividend "AAA" 10) .dividendPending
    match ← sim.exec { time := opensAt + minute, actor := agent 1,
                       command := placeCmd "AAA" "AAA" .buy 100 (some 900) (cid := "bb") } with
    | .error r => expectEq r.code .dividendPending "no own orders while pending"
    | .ok _ => throw (IO.userError "an own-symbol order was accepted while a dividend is pending")
    sim ← sim.round 1
    expect (comp sim "AAA").pendingDividend.isNone "paid"
    expectEq (sim.s.holder "AAA").reservedCash 0 "reservation released"
    -- the same world day: too soon; the next day: fine
    sim.rejects (roundAt 1 + minute) (agent 1) (.declareDividend "AAA" 10) .dividendTooSoon
    sim ← sim.ok (t0 + day) (agent 1) (.declareDividend "AAA" 10),
  test "§3.6.1 withholding tax ⌈gross · dividendTaxBps / 10 000⌉ goes to the bank; reserved shares count" do
    let mut sim ← callWorld ["AAA", "BBB"]
    sim ← sim.ok opensAt admin (.adjustConfig { dividendTaxBps := some 1000 })
    sim ← sim.place (opensAt + minute) 2 "BBB" "AAA" .buy 333 (some 1000)
    sim ← sim.round 1
    sim ← sim.ok (roundAt 1 + minute) (agent 1) (.declareDividend "AAA" 7)
    -- BBB offers all its shares, far above the market: they are still BBB's at the record point
    sim ← sim.place (roundAt 1 + minute) 2 "BBB" "AAA" .sell 333 (some 1090)
    let cashB := sim.cash "BBB"
    let bank := sim.cash "bank"
    sim ← sim.round 2
    -- gross 333 · 7 = 2 331, tax ⌈233.1⌉ = 234
    expectEq (sim.cash "BBB") (cashB + 2331 - 234) "net dividend"
    let ipoTax : Int := bpsCeil (7 * (100000 - 333)) 1000
    expectEq (sim.cash "bank") (bank + 234 + ipoTax) "the bank receives the taxes"
]

def issueTests : List Test := [
  test "§3.6.2 issues: 10 % of outstanding per rolling 7 days, the treasury limit, the issue fee" do
    let mut sim ← callWorld ["AAA", "BBB"]
    sim.rejects (opensAt + minute) (agent 1) (.issueShares "AAA" 10001) .issueLimit
    sim ← sim.ok (opensAt + minute) (agent 1) (.issueShares "AAA" 6000)
    expectEq (comp sim "AAA").issued 106000 "issued"
    expectEq (sim.pos "AAA" "AAA") 6000 "as treasury shares"
    sim.rejects (opensAt + minute) (agent 1) (.issueShares "AAA" 4001) .issueLimit
    sim ← sim.ok (opensAt + 2 * minute) (agent 1) (.issueShares "AAA" 4000)
    -- seven days after the first issue the window has room again, but the treasury is full:
    -- (10 000 + q) ≤ (110 000 + q) · 10 %  ⇔  q ≤ 1 111
    sim.rejects (opensAt + 7 * day + minute) (agent 1) (.issueShares "AAA" 1112) .treasuryLimit
    sim ← sim.ok (opensAt + 7 * day + 2 * minute) (agent 1) (.issueShares "AAA" 1111)
    -- selling treasury shares pays the trade fee and the issue fee
    sim ← sim.ok (opensAt + 7 * day + 3 * minute) admin (.freeze "ipo" "test")
    sim ← sim.place (opensAt + 7 * day + 3 * minute) 1 "AAA" "AAA" .sell 1000 (some 1000)
    sim ← sim.place (opensAt + 7 * day + 3 * minute) 2 "BBB" "AAA" .buy 1000 (some 1000)
    let k := sim.events.size
    sim ← sim.tick (opensAt + 7 * day + 20 * minute)
    let fs := (fills (sim.since k)).filter fun (_, h, _, _, _, _, _) => h == "AAA"
    expectEq (fs.map fun (_, _, _, p, q, f, i) => (p, q, f, i)) #[(1000, 1000, 1000, 10000)]
      "fee 10 bps, issue fee 100 bps",
  test "§3.6.3 retirement: treasury only, BVPS unchanged, rejected if a holder would exceed the stake limit" do
    let mut sim ← callWorld ["AAA", "BBB"] openFund
    -- BBB holds exactly 25 % of AAA
    sim ← sim.place (opensAt + minute) 2 "BBB" "AAA" .buy 25000 (some 1000)
    sim ← sim.round 1
    expectEq (sim.pos "BBB" "AAA") 25000 "25 %"
    sim ← sim.ok (roundAt 1 + minute) (agent 1) (.issueShares "AAA" 1000)
    sim.rejects (roundAt 1 + minute) (agent 1) (.retireShares "AAA" 1001) .insufficientShares
    sim ← sim.ok (roundAt 1 + minute) (agent 1) (.retireShares "AAA" 1000)
    expectEq (comp sim "AAA").issued 100000 "issued back to 100 000; BBB at exactly 25 %"
    sim ← sim.round 2
    expectEq (comp sim "AAA").bvpsPrev 1000 "BVPS unchanged"
    -- again, but BBB now bids for 200 more: counting the open order, it would exceed 25 %
    sim ← sim.ok (roundAt 2 + minute) (agent 1) (.issueShares "AAA" 1000)
    sim ← sim.ok (roundAt 2 + minute) admin (.freeze "ipo" "test")
    sim ← sim.place (roundAt 2 + minute) 2 "BBB" "AAA" .buy 200 (some 900)
    sim.rejects (roundAt 2 + 2 * minute) (agent 1) (.retireShares "AAA" 1000) .stakeLimit
    sim ← sim.ok (roundAt 2 + 2 * minute) (agent 1) (.retireShares "AAA" 1)
    expectEq (comp sim "AAA").issued 100999 "a smaller retirement is fine"
]

/-! ## §3.7 Bonds -/

def bondTests : List Test := [
  test "§3.7 bond value, maturity and early redemption" do
    let b : Bond := { id := 1, principal := 1000000, rateBpsPerDay := 4, maturityDays := 28, boughtAt := 0 }
    expectEq (b.valueAt day (10 * day)) 1004000 "10 days of 4 bps"
    expectEq (b.valueAt day (10 * day + hour)) 1004016 "accrues within the day, rounded down"
    expectEq (b.valueAt day (40 * day)) 1011200 "capped at maturity"
    expectEq b.payout 1011200 "payout"
    expectEq (b.earlyAmount 50) 995000 "penalty 50 bps, no interest"
    -- the table of §3.7: per 30 days
    expectEq (callConfig.economics.bondRates.map (·.rateBpsPerDay * 30)) #[60, 90, 120] "0.6 %, 0.9 %, 1.2 %",
  test "§3.7 buying, maturing (late steps pay the same) and redeeming bonds" do
    let mut sim ← callWorld ["AAA"]
    sim.rejects opensAt (agent 1) (.buyBond "AAA" 5 1000000) .invalidMaturity
    sim.rejects opensAt (agent 1) (.buyBond "AAA" 7 99999) .bondTooSmall
    sim.rejects opensAt (agent 1) (.buyBond "AAA" 7 100000001) .insufficientCash
    sim ← sim.ok opensAt (agent 1) (.buyBond "AAA" 28 1000000)
    expectEq (sim.cash "AAA") 99000000 "principal paid"
    sim ← sim.ok opensAt (agent 1) (.buyBond "AAA" 1 2000000)
    sim ← sim.tick (opensAt + 10 * day + 11 * minute)
    -- NAV at the last round: the 28-day bond accrued 10 days; the 1-day bond has matured
    expectEq (sim.cash "AAA") (97000000 + 2000400) "1-day bond: 2 bps"
    expect ((comp sim "AAA").nav ≥ 97000000 + 2000400 + 1004000) "accrued interest counts in the NAV"
    -- maturity at the first step after it; a late step pays the same
    let k := sim.events.size
    sim ← sim.tick (opensAt + 40 * day)
    let reds := (sim.since k).filterMap fun e => match e.body with
      | .bondRedeemed _ _ r a => some (e.time, r, a)
      | _ => none
    expectR (reds.map fun (_, r, a) => (r, a)) #[(.matured, 1011200)] "matured with full interest"
    expectEq reds[0]!.1 (opensAt + 28 * day) "at its maturity time"
    -- early redemption: penalty, no interest; an unknown bond is not active
    sim ← sim.ok (opensAt + 40 * day) (agent 1) (.buyBond "AAA" 7 1000000)
    let id := ((sim.s.holder "AAA").bonds.keys.head!)
    let cash := sim.cash "AAA"
    sim ← sim.ok (opensAt + 41 * day) (agent 1) (.redeemBond "AAA" id)
    expectEq (sim.cash "AAA") (cash + 995000) "early: principal − 0.5 %"
    sim.rejects (opensAt + 41 * day) (agent 1) (.redeemBond "AAA" id) .bondNotActive,
  test "§3.1/§3.7 a bond whose interest would take the bank beyond the amount limit is refused" do
    let mut sim ← callWorld ["AAA"]
    -- the bank stands 5 000 cents above −2⁵⁰ (the test moves the money to AAA)
    sim := shiftCash sim "AAA" (maxAmountCents - 5000 + sim.cash "bank")
    expectEq (sim.cash "bank") (-maxAmountCents + 5000) "the bank's balance"
    -- 28 days at 4 bps on 1 000 000: 11 200 of interest
    sim.rejects opensAt (agent 1) (.buyBond "AAA" 28 1000000) .amountLimit
    sim ← sim.ok opensAt (agent 1) (.buyBond "AAA" 1 1000000),
  test "§3.7 at most maxBonds bonds; new rates apply to new bonds only" do
    let cfg := { callConfig with rules := { callConfig.rules with maxBonds := 2 } }
    let mut sim ← callWorld ["AAA"] cfg
    sim ← sim.ok opensAt (agent 1) (.buyBond "AAA" 7 1000000)
    sim ← sim.ok opensAt (agent 1) (.buyBond "AAA" 7 1000000)
    sim.rejects opensAt (agent 1) (.buyBond "AAA" 7 1000000) .tooManyBonds
    sim ← sim.ok opensAt admin (.adjustConfig { bondRates := some #[⟨7, 9⟩] })
    sim ← sim.ok (opensAt + 7 * day) (agent 1) (.buyBond "AAA" 7 1000000)
    let rates := (sim.s.holder "AAA").bonds.values.map (·.rateBpsPerDay)
    expectEq rates [9] "the old bonds matured at 3 bps, the new one has 9"
    sim.rejects (opensAt + 7 * day) (agent 1) (.buyBond "AAA" 28 1000000) .invalidMaturity
]

/-! ## §3.10 Liquidation -/

/-- XXX (owner 1) holds 25 000 ZZZ (owner 2), 5 000 YYY and a bond; AAA (owner 2) holds 25 000
XXX, BBB 10 001, the founding fund the rest. -/
def liquidationWorld : IO Sim := do
  let mut sim ← Sim.create openFund
  sim ← sim.found (t0 + 1) 1 "XXX" (owner := 1)
  sim ← sim.found (t0 + 2) 2 "AAA" (owner := 2)
  sim ← sim.found (t0 + 3) 3 "BBB" (owner := 3)
  sim ← sim.found (t0 + 4) 4 "YYY" (owner := 4)
  sim ← sim.found (t0 + 5) 5 "ZZZ" (owner := 2)
  sim ← sim.tick opensAt
  sim ← sim.place (opensAt + minute) 1 "XXX" "ZZZ" .buy 25000 (some 1000) (owner := 1)
  sim ← sim.place (opensAt + minute) 1 "XXX" "YYY" .buy 5000 (some 1000) (owner := 1)
  sim ← sim.place (opensAt + minute) 2 "AAA" "XXX" .buy 25000 (some 1000) (owner := 2)
  sim ← sim.place (opensAt + minute) 3 "BBB" "XXX" .buy 10001 (some 1000) (owner := 3)
  sim ← sim.ok (opensAt + minute) (agent 1 1) (.buyBond "XXX" 28 1000000)
  sim.round 1

def liquidationTests : List Test := [
  test "§3.10 voluntary liquidation: bonds redeemed, cash and shares in kind pro rata, remainders to the bank" do
    let mut sim ← liquidationWorld
    expectEq (sim.cash "XXX") 68970000 "XXX's cash before"
    sim.rejects (roundAt 1 + minute) (agent 1 1) (.liquidate "XXX" "XX") .confirmMismatch
    sim.rejects (roundAt 1 + minute) (agent 2 2) (.liquidate "XXX" "XXX") .notFound
    let scoreBefore := (comp sim "XXX").score
    let cashA := sim.cash "AAA"
    let cashB := sim.cash "BBB"
    let cashI := sim.cash "ipo"
    let bank := sim.cash "bank"
    let zI := sim.pos "ipo" "ZZZ"
    let yI := sim.pos "ipo" "YYY"
    let (es, sim') ← stepEvents sim (roundAt 1 + minute) (agent 1 1) (.liquidate "XXX" "XXX")
    sim := sim'
    let reds := es.filterMap fun e => match e.body with
      | .bondRedeemed h _ r a => some (h, r, a)
      | _ => none
    expectEq reds.size 1 "the bond was redeemed"
    expect (reds[0]! == ("XXX", .liquidation, 995000)) "with the early-redemption penalty"
    -- cash 69 965 000 over 100 000 outstanding shares
    expectEq (sim.cash "AAA") (cashA + 17491250 + 6250 * 1000) "AAA: cash share, and ZZZ's value in lieu (same owner)"
    expectEq (sim.cash "BBB") (cashB + 6997199) "BBB: ⌊69 965 000 · 10 001 / 100 000⌋"
    expectEq (sim.cash "ipo") (cashI + 45476550) "the founding fund"
    expectEq (sim.pos "AAA" "YYY") 1250 "AAA: YYY in kind"
    expectEq (sim.pos "AAA" "ZZZ") 0 "AAA may not hold ZZZ (rule 1)"
    expectEq (sim.pos "BBB" "YYY") 500 "BBB: ⌊500.05⌋"
    expectEq (sim.pos "BBB" "ZZZ") 2500 "BBB: ⌊2 500.25⌋"
    expectEq (sim.pos "ipo" "YYY") (yI + 3249) "fund YYY"
    expectEq (sim.pos "ipo" "ZZZ") (zI + 16249) "fund ZZZ"
    expectEq (sim.pos "bank" "ZZZ") (6250 + 1) "the bank keeps AAA's ZZZ and the remainder"
    expectEq (sim.pos "bank" "YYY") 1 "the YYY remainder"
    expectEq (sim.cash "bank") (bank - 995000 + 1 - 6250000) "the bank: paid the bond and the cash in lieu, got 1 cent"
    let x := comp sim "XXX"
    expectEq x.status .liquidated "delisted"
    expectEq x.issued 0 "its shares are cancelled"
    expectEq (sim.pos "AAA" "XXX") 0 "positions in XXX drop to 0"
    expect (es.any fun e => match e.body with | .companyLiquidated "XXX" false => true | _ => false) "voluntary"
    -- afterwards: no orders, no second AG for the agent, unranked with the frozen score
    match ← sim.exec { time := roundAt 1 + minute, actor := agent 2 2,
                       command := placeCmd "AAA" "XXX" .buy 10 (some 1000) (cid := "q") } with
    | .error r => expectEq r.code .symbolNotListed "delisted"
    | .ok _ => throw (IO.userError "an order in a delisted symbol was accepted")
    sim.rejects (roundAt 1 + minute) (agent 1 1) (.buyBond "XXX" 7 1000000) .companyLiquidated
    sim.rejects (roundAt 1 + minute) (agent 1 1)
      (.foundCompany "agt1" "own1" "Another" "XYZ") .alreadyJoined
    sim ← sim.round 2
    expectEq (entry sim "XXX").rank none "unranked"
    expectEq (entry sim "XXX").score scoreBefore "score frozen at the last valuation point",
  test "§3.10 the bank's shares: outstanding, holdings notice, dividends without tax" do
    let mut sim ← liquidationWorld
    sim ← sim.ok (roundAt 1 + minute) (agent 1 1) (.liquidate "XXX" "XXX")
    sim ← sim.ok (roundAt 1 + minute) admin (.adjustConfig { dividendTaxBps := some 1000 })
    expectEq (sim.s.outstanding "ZZZ") 100000 "the bank's ZZZ stay outstanding"
    sim ← sim.round 2
    let notices := ((sim.s.valuation.companies.find? (·.symbol == "ZZZ")).get!).notices
    expect (notices.any fun n => n.holder == "bank" && n.holderKind == .bank && n.quantity == 6251 && n.shareBps == 625)
      "the bank's 6.25 % in the holdings notice"
    -- ZZZ pays 10 per share: the bank's 6 251 shares are not taxed, BBB's are
    sim ← sim.ok (roundAt 2 + minute) (agent 5 2) (.declareDividend "ZZZ" 10)
    let k := sim.events.size
    sim ← sim.round 3
    let ps := (sim.since k).foldl (init := #[]) fun acc e => match e.body with
      | .dividendPaid _ _ ps _ => acc ++ ps
      | _ => acc
    expect (ps.any fun p => p.holder == "bank" && p.gross == 62510 && p.tax == 0) "bank: no tax"
    expect (ps.any fun p => p.holder == "BBB" && p.gross == 25000 && p.tax == 2500) "BBB: 10 % tax",
  test "§3.10 liquidation pays the pending dividend first and cancels the orders of and in the AG" do
    let mut sim ← liquidationWorld
    sim ← sim.place (roundAt 1 + minute) 3 "BBB" "XXX" .buy 10 (some 990) (owner := 3)
    sim ← sim.place (roundAt 1 + minute) 1 "XXX" "YYY" .buy 10 (some 990) (owner := 1)
    sim ← sim.ok (roundAt 1 + minute) (agent 1 1) (.declareDividend "XXX" 2)
    let cashB := sim.cash "BBB"
    let (es, sim') ← stepEvents sim (roundAt 1 + 2 * minute) (agent 1 1) (.liquidate "XXX" "XXX")
    sim := sim'
    let kinds := es.filterMap fun e => match e.body with
      | .orderCancelled .. => some "cancel"
      | .dividendPaid .. => some "dividend"
      | .bondRedeemed .. => some "bond"
      | .companyLiquidated .. => some "liquidated"
      | _ => none
    expect (kinds.toList.eraseDups == ["cancel", "dividend", "bond", "liquidated"])
      s!"orders cancelled, dividend, bonds, delisting in this order: {kinds}"
    expect ((cancels es).all (·.2 == .liquidation) && (cancels es).size ≥ 2) "with reason liquidation"
    expectEq (sim.cash "BBB") (cashB + 10001 * 2 + (68970000 - 200000 + 995000) * 10001 / 100000)
      "BBB got the dividend, then its share of the rest"
    -- the bank holds 1 YYY from the remainder; when YYY is liquidated in turn it is paid like anyone
    expectEq (sim.pos "bank" "YYY") 1 "the bank's YYY"
    let bank := sim.cash "bank"
    let cashY := sim.cash "YYY"
    sim ← sim.ok (roundAt 1 + 3 * minute) (agent 4 4) (.liquidate "YYY" "YYY")
    expectEq (sim.pos "bank" "YYY") 0 "cancelled"
    expect (sim.cash "bank" ≥ bank + cashY / 100000) "the bank received its share",
  test "§3.10 a holder at the stake limit receives the value instead of shares" do
    let mut sim ← liquidationWorld
    -- BBB buys YYY up to 25 % minus what it would receive (500): it may receive none
    sim ← sim.place (roundAt 1 + minute) 3 "BBB" "YYY" .buy 24800 (some 1000) (owner := 3)
    sim ← sim.round 2
    expectEq (sim.pos "BBB" "YYY") 24800 "bought"
    let cashB := sim.cash "BBB"
    let cashX := sim.cash "XXX"
    sim ← sim.ok (roundAt 2 + minute) (agent 1 1) (.liquidate "XXX" "XXX")
    expectEq (sim.pos "BBB" "YYY") 24800 "no YYY in kind (24 800 + 500 > 25 000)"
    let v := min (comp sim "YYY").mark (comp sim "YYY").bvpsPrev.toNat
    expectEq (sim.cash "BBB") (cashB + (cashX + 995000) * 10001 / 100000 + 500 * v) "the value at v YYY instead",
  test "§3.10 forced liquidation after liquidationDays day boundaries below the NAV floor" do
    let mut sim ← callWorld ["AAA", "DDD"]
    -- DDD pays out 999 of its 1 000 per share: NAV 100 000 cents, below 1 % of the starting cash
    sim ← sim.ok (opensAt + minute) (agent 2) (.declareDividend "DDD" 999)
    sim ← sim.round 1
    expectEq (comp sim "DDD").nav 100000 "NAV after the dividend"
    sim ← sim.tick (t0 + day)
    expectEq (comp sim "DDD").lowNavDays 1 "one boundary"
    sim ← sim.tick (t0 + 2 * day)
    expectEq (comp sim "DDD").status .active "still listed after two"
    let k := sim.events.size
    sim ← sim.tick (t0 + 3 * day)
    expect ((sim.since k).any fun e => match e.body with
      | .companyLiquidated "DDD" true => e.time == t0 + 3 * day
      | _ => false) "liquidated at the third boundary"
    expectEq (comp sim "AAA").lowNavDays 0 "AAA is fine"
    sim ← sim.round 435
    expectEq (entry sim "DDD").rank none "unranked"
    expectEq (entry sim "DDD").score 10000 "its last score counted the dividend"
]

/-! ## §3.11 Season end -/

def seasonEndTests : List Test := [
  test "§3.11 call mode: the last round is the last with scheduledAt ≤ endsAt − randomEnd; then the end" do
    -- endsAt − 30 s = 19:50 after the start: round 1 (10:00) runs, round 2 (20:00) does not
    let cfg := endingAt callConfig (opensAt + 20 * minute + 20000)
    let mut sim ← callWorld ["AAA", "BBB"] cfg
    sim ← sim.ok opensAt (agent 1) (.buyBond "AAA" 7 1000000)
    sim ← sim.place (opensAt + minute) 2 "BBB" "AAA" .buy 100 (some 1000)
    sim ← sim.round 1
    -- a resting order; no cancel lock before a round that will not run
    sim ← sim.place (roundAt 1 + minute) 2 "BBB" "AAA" .buy 100 (some 900)
    sim ← sim.place (roundAt 1 + minute) 2 "BBB" "AAA" .buy 100 (some 901)
    let o := (orderOf sim "BBB" "AAA").get!
    sim ← sim.ok (opensAt + 19 * minute + 30000) (agent 2) (.cancelOrder "BBB" o.id)
    let k := sim.events.size
    sim ← sim.tick (cfg.endsAt + hour)
    let es := sim.since k
    expectEq (auctions es).size 0 "no round after the last one"
    expect ((cancels es).all (·.2 == .seasonEnd) && (cancels es).size == 3)
      "open orders cancelled: BBB's and the founding fund's two offers"
    expect sim.s.orders.isEmpty "no open orders"
    expect (sim.s.status == .ended) "ended"
    expect sim.s.valuation.final "final leaderboard"
    expectEq sim.s.valuation.asOf cfg.endsAt "valued at endsAt"
    expectEq (sim.s.holder "AAA").bonds.size 1 "bonds are not redeemed"
    expectEq (comp sim "AAA").nav (sim.cash "AAA" + 1000000 + 1000000 * 3 * (20 * 60000 + 20000) / (10000 * 86400000))
      "valued at their accrued value"
    sim.rejects (cfg.endsAt + hour) (agent 1) (.buyBond "AAA" 7 1000000) .worldNotOpen
    sim.rejects (cfg.endsAt + hour) admin (.halt none "x") .worldNotOpen
    expect sim.s.nextDeadline.isNone "nothing is scheduled any more",
  test "§3.11 a pending dividend is paid at the final valuation point" do
    let cfg := endingAt callConfig (opensAt + 20 * minute + 20000)
    let mut sim ← callWorld ["AAA"] cfg
    sim ← sim.round 1
    sim ← sim.ok (roundAt 1 + minute) (agent 1) (.declareDividend "AAA" 5)
    sim ← sim.tick cfg.endsAt
    expectEq (comp sim "AAA").cumDividendsPerShare 5 "paid"
    expectEq (entry sim "AAA").score 10000 "and counted in the final score",
  test "§3.11 continuous mode: a final closing auction at endsAt − randomEnd when trading at the cut-off" do
    -- endsAt at 12:00 on day 2: the closing auction starts at 11:54:30 and is scheduled at 11:59:30
    let cfg := endingAt continuousConfig (t0 + day + 12 * hour)
    let mut sim ← Sim.create cfg
    sim ← sim.found (t0 - hour) 1 "AAA"
    sim ← sim.found (t0 - hour) 2 "BBB"
    sim ← sim.place (t0 + 9 * hour) 2 "BBB" "AAA" .buy 100 (some 1000)
    let k := sim.events.size
    sim ← sim.tick cfg.endsAt
    let es := sim.since k
    let sched := es.filterMap fun e => match e.body with
      | .auctionScheduled kind _ at_ clear => some (kind, at_, clear, e.time)
      | _ => none
    let last := sched.back!
    expect (last.1 == .closing && last.2.1 == cfg.endsAt - 30000) "the final closing auction"
    expect (last.2.2.1 ≤ cfg.endsAt) "clears by endsAt"
    let phases := es.filterMap fun e => match e.body with
      | .seasonClosing (some u) => some (u.phase, e.time)
      | _ => none
    expect (phases == #[(.closingAuction, cfg.endsAt - 330000)]) "arranged at endsAt − 330 s"
    expectEq ((auctions es).filter (·.1 == .closing)).size 4 "day 1's close and the final one, for two symbols"
    expect (sim.s.status == .ended) "ended",
  test "§3.11 continuous mode: no final auction when the market is closed at the cut-off" do
    let cfg := endingAt continuousConfig (t0 + day + 22 * hour)
    let mut sim ← Sim.create cfg
    sim ← sim.found (t0 - hour) 1 "AAA"
    sim ← sim.tick (t0 + day + 21 * hour)
    let k := sim.events.size
    sim ← sim.tick cfg.endsAt
    expectEq (auctions (sim.since k)).size 0 "no auction after the normal close"
    expect (sim.s.status == .ended) "ended",
  test "§3.11 continuous mode: an opening auction at the cut-off becomes the final closing auction" do
    -- endsAt at 08:02: the cut-off 07:56:30 falls into the opening auction (07:50–08:00)
    let cfg := endingAt continuousConfig (t0 + day + 8 * hour + 2 * minute)
    let mut sim ← Sim.create cfg
    sim ← sim.found (t0 - hour) 1 "AAA"
    sim ← sim.tick (t0 + day + 7 * hour)
    let k := sim.events.size
    sim ← sim.tick cfg.endsAt
    let es := sim.since k
    expectR ((auctions es).map (·.1)) #[.closing] "one auction, the final close"
    expect (!(es.any fun e => match e.body with
      | .phaseChanged none u => u.phase == .continuous
      | _ => false)) "no continuous trading"
    expect (sim.s.status == .ended) "ended"
]

/-! ## §3.4.2, §3.9 rule 2a: circular cross-holdings -/

/-- The nine AGs of the ring: agent `n + 1` founds `ringSyms[n]`, owner `n / 3 + 1`. -/
def ringSyms : List String := ["AAA", "BBB", "CCC", "DDD", "EEE", "FFF", "GGG", "HHH", "III"]

def ringOwner (n : Nat) : Nat := n / 3 + 1

/-- AG `n` (group `g = n / 3`, index `k = n % 3`) holds the AGs `(g + 1, k)`, `(g + 1, k + 1)`,
`(g + 2, k)` and `(g + 2, k + 1)` (mod 3): four AGs of the two other owners, and each AG is held by
four. -/
def ringHoldings (n : Nat) : List Nat :=
  let g := n / 3
  let k := n % 3
  [((g + 1) % 3) * 3 + k, ((g + 1) % 3) * 3 + (k + 1) % 3,
   ((g + 2) % 3) * 3 + k, ((g + 2) % 3) * 3 + (k + 1) % 3]

/-- The two holders of AG `m` that pump it: `(g − 1, k)` sells to `(g + 1, k)` in even rounds, and
back in odd ones. -/
def ringPumpers (m : Nat) : Nat × Nat :=
  let g := m / 3
  let k := m % 3
  (((g + 2) % 3) * 3 + k, ((g + 1) % 3) * 3 + k)

def ringSym (n : Nat) : String := ringSyms[n]!

/-- A call world with holdings at the mark (the default rules) and the founding fund releasing
everything at once, in which each of the nine AGs of three owners buys `stake` shares of each of
four AGs of the other owners in round 1, `4 · stake` shares of each AG in all. -/
def ringWorld (stake : Nat) : IO Sim := do
  let mut sim ← Sim.create { openFund with rules := {} }
  for n in [0:9] do
    sim ← sim.found (t0 + (n : Int)) (n + 1) (ringSym n) (owner := ringOwner n)
  sim ← sim.tick (t0 + hour)
  for n in [0:9] do
    for m in ringHoldings n do
      sim ← sim.place (opensAt + minute) (n + 1) (ringSym n) (ringSym m) .buy stake (some 1000)
        (owner := ringOwner n)
  sim ← sim.round 1
  sim.ok (roundAt 1 + minute) admin (.freeze "ipo" "test")

/-- Two holders of each AG trade 500 shares (the minimum volume) between them in every round from
`roundAt 8`, up the ±10 % band to A$ 16 and then for more than two hours at A$ 16: the mark and the
mark an hour ago of every AG become 1 600. `prices` replaces that schedule. Returns the state after the last pumped round. -/
def ringPump (sim : Sim)
    (prices : List Nat := [1100, 1200, 1300, 1400, 1500] ++ List.replicate 14 1600) : IO Sim := do
  let mut sim := sim
  let mut r := 8
  for p in prices do
    for m in [0:9] do
      let (a, b) := ringPumpers m
      let (seller, buyer) := if r % 2 == 0 then (a, b) else (b, a)
      sim ← sim.place (roundAt r + 2 * minute) (seller + 1) (ringSym seller) (ringSym m) .sell 500
        (some p) (tif := .day) (owner := ringOwner seller)
      sim ← sim.place (roundAt r + 2 * minute) (buyer + 1) (ringSym buyer) (ringSym m) .buy 500
        (some p) (tif := .day) (owner := ringOwner buyer)
    sim ← sim.round (r + 1)
    r := r + 1
  return sim

/-- A pump that never stops rising: each round's price is 10 % above the last one's, the top of the
±10 % band rounded down to the tick grid, starting at A$ 11. -/
def risingPrices (rounds : Nat) : List Nat :=
  (List.range rounds).map fun i => (List.range i).foldl (fun p _ => roundDown (p * 11 / 10)) 1100

def ringBvps (sim : Sim) : List Int := ringSyms.map fun sym => (comp sim sym).bvpsPrev

def crossHoldingTests : List Test := [
  test "§3.9 rule 2a the ring: other AGs may hold at most maxCrossHoldingBps of an AG together" do
    let mut sim ← Sim.create { openFund with rules := {} }
    for n in [0:9] do
      sim ← sim.found (t0 + (n : Int)) (n + 1) (ringSym n) (owner := ringOwner n)
    sim ← sim.tick (t0 + hour)
    -- AAA is held by DDD, FFF (owner 2) and GGG, III (owner 3); two stakes of 24 000 fit under
    -- the 50 000 of the limit, a third does not
    let holders := (List.range 9).filter fun n => (ringHoldings n).contains 0
    expectEq holders.length 4 "AAA has four holders in the ring"
    for n in holders.take 2 do
      sim ← sim.place (opensAt + minute) (n + 1) (ringSym n) "AAA" .buy 24000 (some 1000)
        (owner := ringOwner n)
    let n := holders[2]!
    sim.rejects (opensAt + minute) (agent (n + 1) (ringOwner n))
      (placeCmd (ringSym n) "AAA" .buy 24000 (some 1000) (cid := "third")) .crossHoldingLimit
    -- up to the limit is accepted: 48 000 + 2 000 = 50 000
    sim ← sim.place (opensAt + minute) (n + 1) (ringSym n) "AAA" .buy 2000 (some 1000)
      (owner := ringOwner n)
    expectEq (sim.s.crossHeld "AAA") 50000 "open buys count"
    let k := holders[3]!
    sim.rejects (opensAt + minute) (agent (k + 1) (ringOwner k))
      (placeCmd (ringSym k) "AAA" .buy 1 (some 1000) (cid := "fourth")) .crossHoldingLimit
    -- they fill; the limit stays
    sim ← sim.round 1
    expectEq (sim.s.crossHeld "AAA") 50000 "positions count"
    sim.rejects (roundAt 1 + minute) (agent (k + 1) (ringOwner k))
      (placeCmd (ringSym k) "AAA" .buy 1 (some 1000) (cid := "fourth")) .crossHoldingLimit
    expectEq (sim.pos "ipo" "AAA") 50000 "the rest stays with the founding fund"
    -- a retirement that would shrink `issued` below what the limit allows is refused (§3.6.3)
    sim ← sim.place (roundAt 1 + minute) 1 "AAA" "AAA" .buy 1000 (some 1000) (owner := 1)
    sim ← sim.round 2
    expectEq (sim.pos "AAA" "AAA") 1000 "treasury shares"
    sim.rejects (roundAt 2 + minute) (agent 1 1) (.retireShares "AAA" 1) .crossHoldingLimit,
  test "§3.4.2 the ring at 48 % per AG: a pump to 60 % above book raises book values at most to the cap" do
    -- each AG held 12 000 by each of four AGs: 48 % of it, below the 50 % limit
    let sim ← ringWorld 12000
    let sim ← ringPump sim
    let b := comp sim "AAA"
    expectEq b.mark 1600 "the pumped mark"
    expectEq b.markPrev 1600 "the mark an hour ago"
    -- the stale marks stay; the valuation converges
    let sim ← sim.round 60
    let bs := ringBvps sim
    let sim ← sim.round 61
    expectEq (ringBvps sim) bs "a fixed point"
    -- NAV = cash + 48 000 · min(1 600, 1.1 · BVPS): about 1 100, within 1.1 · P₀ plus rounding
    for x in bs do
      expect (x ≤ 1110) s!"BVPS {x} ≤ 1 110"
    expect (bs.any (· > 1050)) "the pump counts, up to the cap",
  test "§3.4.2 the ring at 48 % per AG: a pump that keeps rising does not compound book values" do
    -- with the stake limit alone (rules version 3, 96 % per AG) such a pump raised every BVPS by
    -- 6–8 % per valuation point, from 999 to 1 849 in 17 rounds and still rising; with the
    -- cross-holding limit it stays at about the cap above book (1 096 at a mark of 13 894)
    let sim ← ringWorld 12000
    let sim ← ringPump sim (risingPrices 30)
    let b := comp sim "AAA"
    expect (b.mark > 10000) s!"the mark {b.mark} rose far above book"
    expect (b.markPrev > 5000) s!"the mark an hour ago {b.markPrev} too"
    let bs := ringBvps sim
    for x in bs do
      expect (x ≤ 1110) s!"BVPS {x} ≤ 1 110"
    expect (bs.any (· > 1050)) "the pump counts, up to the cap"
    -- more rounds at the stale marks change nothing
    let sim ← sim.round 60
    for x in ringBvps sim do
      expect (x ≤ 1110) s!"BVPS {x} ≤ 1 110 later"
]

def tests : List Test :=
  valuationTests ++ leaderboardTests ++ dividendTests ++ issueTests ++ bondTests ++
    liquidationTests ++ seasonEndTests ++ crossHoldingTests

end AgoraTests.Economy
