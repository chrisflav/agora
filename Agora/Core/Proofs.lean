import Agora.Core.Auction
import Agora.Core.Invariants

/-!
# Proofs (docs/design.md §5.7)

The theorems §5.7 lists, checked by `lake build`:

- `allocate_spec`: the allocation of §4.5 lists every executable order once (a permutation of
  the input), never gives an order more than its remaining quantity, and allocates exactly `V`
  shares whenever the orders hold at least `V`;
- `fee_mono`, and `fee_le_perShare` / `fill_cost_le_reservation`: the trade fee is monotone and a
  buy order's reservation (`reservePerShare`) covers every fill at or below its limit, however
  the order is split;
- `clearingPrice_in_band`: the clearing price lies within the auction's candidate band;
- `Conservation.totalCash_apply_fill_pair` and `Conservation.totalShares_apply_fill_pair`:
  applying the two fills of an execution to a world state preserves I1 (total cash) and I2
  (total shares of every AG), stated on the real `WorldState` and `apply`.

And, for valuation, bonds, dividends and liquidation (§3.4, §3.6.1, §3.7, §3.10):

- `Conservation.totalCash_apply_transfer`, `…_bondBought`, `…_bondRedeemed`: cash transfers
  (grants, order fees, liquidation shares, cash in lieu), buying and redeeming bonds preserve I1;
  `Conservation.totalShares_apply_sharesTransferred`: moving shares in a liquidation preserves I2;
- `bond_value_le_payout`, `bond_value_at_maturity`, `bond_value_mono`, `bond_early_le_principal`:
  a bond's value grows with time up to its payout, which it reaches at maturity; an early
  redemption pays at most the principal;
- `tax_le_gross`: the dividend withholding tax never exceeds the dividend;
- `distribution_le`: the pro-rata shares of a liquidation never exceed what the AG has, so the
  bank's remainder is never negative;
- `valuationPrice_ge_floor`, `valuationPrice_le_markup`, `valuationPrice_le_prev`,
  `valuationPrice_le_max`, `valuationPrice_of_le`: holdings are valued at least `maxMarkdownBps`
  below and at most `maxMarkupBps` above the issuer's previous book value (the hard bound), never
  above both the mark an hour ago and the previous book value nor above both the mark and the
  previous book value, and exactly at the mark between those bounds;
- `valuationPrice_stale`, `markBefore_set`, `markBefore_stale`: the mark an hour ago counts only
  if volume set the mark of a valuation point more than a window earlier; otherwise it is `0` and
  holdings are valued at most at `max(floor, BVPS_prev)`, so the part above book needs two windows
  that both traded enough volume (`Valuation.markPrevOf`);
  `valuationPrice_ge_bvps`: by default a mark below book never lowers a valuation;
  `valuationPrice_markup_zero`, `valuationPrice_book_le_mark`: with `maxMarkupBps = 0` they are
  valued at most at the previous book value (the rule of rules version 2), and without a floor
  at most at the mark;
- `crossIssuer_value_le`, `crossIssuer_total_le`, `bounded_of_step`, `crossHoldings_bounded`: under
  the cross-holding limit (§3.9 rule 2a), the treasury limit and the markup cap, one valuation
  point passes on at most `maxCrossHoldingBps · (10 000 + maxMarkupBps) / ((10 000 −
  maxTreasuryBps) · 10 000)` of the AGs' total NAV through their holdings of each other, so the
  total NAV, and every book value, stays bounded however the AGs hold each other.
-/

namespace Agora.Proofs
open Agora

theorem fee_mono (bps : Bps) {a b : Nat} (h : a ≤ b) : fee bps a ≤ fee bps b := by
  simp only [fee, bpsCeil, ceilDiv]
  simp only [show (10000 : Nat) ≠ 0 by decide, ite_false]
  apply Nat.div_le_div_right
  have := Nat.mul_le_mul_right bps h
  omega

/-- `⌈q·x/b⌉ ≤ q·⌈x/b⌉`. -/
theorem ceil_mul_le (q x : Nat) : (q * x + 10000 - 1) / 10000 ≤ q * ((x + 10000 - 1) / 10000) := by
  have hx : x ≤ 10000 * ((x + 10000 - 1) / 10000) := by
    have := Nat.lt_mul_div_succ (x + 10000 - 1) (show 0 < 10000 by decide)
    omega
  have : q * x ≤ 10000 * (q * ((x + 10000 - 1) / 10000)) := by
    have := Nat.mul_le_mul_left q hx
    rw [Nat.mul_left_comm] at this
    exact this
  apply Nat.le_of_lt_succ
  rw [Nat.div_lt_iff_lt_mul (by decide)]
  generalize q * ((x + 10000 - 1) / 10000) = c at *
  have : q * x + 10000 - 1 < (c + 1) * 10000 := by rw [Nat.add_mul]; omega
  exact this

theorem fee_le_perShare (bps : Bps) {p L : Nat} (q : Nat) (h : p ≤ L) :
    fee bps (p * q) ≤ q * fee bps L := by
  have h1 : fee bps (p * q) ≤ fee bps (q * L) :=
    fee_mono bps (by rw [Nat.mul_comm]; exact Nat.mul_le_mul_left q h)
  refine Nat.le_trans h1 ?_
  simp only [fee, bpsCeil, ceilDiv, show (10000 : Nat) ≠ 0 by decide, ite_false]
  rw [Nat.mul_assoc]
  exact ceil_mul_le q (L * bps)

/-- A buy fill never costs more than its reservation: `p·q + fee(p·q) ≤ q · reservePerShare L`
for `p ≤ L` (§4.2, §4.8). -/
theorem fill_cost_le_reservation (bps : Bps) {p L : Nat} (q : Nat) (h : p ≤ L) :
    p * q + fee bps (p * q) ≤ q * reservePerShare bps L := by
  have h1 := fee_le_perShare bps q h
  have h2 : p * q ≤ q * L := by rw [Nat.mul_comm]; exact Nat.mul_le_mul_left q h
  simp only [reservePerShare, Nat.mul_add]
  omega

/-! ## Allocation (§4.5) -/

namespace Alloc
open Auction

/-- Every allocation is within its order's quantity. -/
def Bounded (xs : List Item) : Prop := ∀ x ∈ xs, x.a ≤ x.q

/-- The orders and quantities of a list of items. -/
def keys (xs : List Item) : List (OrderId × Nat) := xs.map fun x => (x.id, x.q)

@[simp] theorem sumA_nil : sumA [] = 0 := rfl
@[simp] theorem sumA_cons (x : Item) (xs : List Item) : sumA (x :: xs) = x.a + sumA xs := by
  simp [sumA]
@[simp] theorem sumQ_nil : sumQ [] = 0 := rfl
@[simp] theorem sumQ_cons (x : Item) (xs : List Item) : sumQ (x :: xs) = x.q + sumQ xs := by
  simp [sumQ]
@[simp] theorem keys_nil : keys [] = [] := rfl
@[simp] theorem keys_cons (x : Item) (xs : List Item) : keys (x :: xs) = (x.id, x.q) :: keys xs := rfl
@[simp] theorem bounded_nil : Bounded [] := by simp [Bounded]
@[simp] theorem bounded_cons (x : Item) (xs : List Item) :
    Bounded (x :: xs) ↔ x.a ≤ x.q ∧ Bounded xs := by simp [Bounded]

theorem clip_keys : ∀ (b : Nat) (xs : List Item), keys (clip b xs) = keys xs
  | _, [] => rfl
  | b, x :: xs => by simp [clip, clip_keys _ xs]

theorem clip_sum_le : ∀ (b : Nat) (xs : List Item), sumA (clip b xs) ≤ b
  | _, [] => by simp [clip]
  | b, x :: xs => by
    have := clip_sum_le (b - min x.a b) xs
    simp only [clip, sumA_cons]
    omega

theorem clip_bounded : ∀ (b : Nat) (xs : List Item), Bounded xs → Bounded (clip b xs)
  | _, [] => fun _ => by simp [clip]
  | b, x :: xs => fun h => by
    simp only [bounded_cons] at h
    simp only [clip, bounded_cons]
    exact ⟨by omega, clip_bounded _ xs h.2⟩

theorem giveBonus_keys : ∀ (k : Nat) (xs : List Item), keys (giveBonus k xs) = keys xs
  | 0, xs => by simp [giveBonus]
  | _ + 1, [] => rfl
  | k + 1, x :: xs => by
    unfold giveBonus
    split <;> simp [giveBonus_keys _ xs]

theorem giveBonus_bounded : ∀ (k : Nat) (xs : List Item), Bounded xs → Bounded (giveBonus k xs)
  | 0, xs, h => by simpa [giveBonus] using h
  | _ + 1, [], _ => by simp [giveBonus]
  | k + 1, x :: xs, h => by
    simp only [bounded_cons] at h
    unfold giveBonus
    split
    · rename_i hc
      simp only [Bool.and_eq_true, decide_eq_true_eq] at hc
      simp only [bounded_cons]
      exact ⟨by omega, giveBonus_bounded _ xs h.2⟩
    · simp only [bounded_cons]
      exact ⟨h.1, giveBonus_bounded _ xs h.2⟩

theorem giveBonus_sum_le : ∀ (k : Nat) (xs : List Item), sumA (giveBonus k xs) ≤ sumA xs + k
  | 0, xs => by simp [giveBonus]
  | _ + 1, [] => by simp [giveBonus]
  | k + 1, x :: xs => by
    unfold giveBonus
    have h1 := giveBonus_sum_le k xs
    have h2 := giveBonus_sum_le (k + 1) xs
    split <;> simp only [sumA_cons] <;> omega

theorem fillGreedy_keys : ∀ (k : Nat) (xs : List Item), keys (fillGreedy k xs) = keys xs
  | _, [] => rfl
  | k, x :: xs => by simp [fillGreedy, fillGreedy_keys _ xs]

theorem fillGreedy_bounded : ∀ (k : Nat) (xs : List Item), Bounded xs → Bounded (fillGreedy k xs)
  | _, [], _ => by simp [fillGreedy]
  | k, x :: xs, h => by
    simp only [bounded_cons] at h
    simp only [fillGreedy, bounded_cons]
    exact ⟨by omega, fillGreedy_bounded _ xs h.2⟩

theorem sumA_le_sumQ : ∀ (xs : List Item), Bounded xs → sumA xs ≤ sumQ xs
  | [], _ => by simp
  | x :: xs, h => by
    simp only [bounded_cons] at h
    have := sumA_le_sumQ xs h.2
    simp only [sumA_cons, sumQ_cons]
    omega

/-- `fillGreedy` adds exactly `k` shares when there is room for them. -/
theorem fillGreedy_sum : ∀ (k : Nat) (xs : List Item), Bounded xs → k + sumA xs ≤ sumQ xs →
    sumA (fillGreedy k xs) = sumA xs + k
  | k, [], _, hk => by simp at hk; simp [fillGreedy]; omega
  | k, x :: xs, h, hk => by
    simp only [bounded_cons] at h
    simp only [sumA_cons, sumQ_cons] at hk
    have hr := sumA_le_sumQ xs h.2
    have ih := fillGreedy_sum (k - min k (x.q - x.a)) xs h.2 (by omega)
    simp only [fillGreedy, sumA_cons]
    omega

theorem finalize_keys (v : Nat) (xs : List Item) : keys (finalize v xs) = keys xs := by
  simp [finalize, fillGreedy_keys, giveBonus_keys, clip_keys]

theorem finalize_bounded (v : Nat) (xs : List Item) (h : Bounded xs) : Bounded (finalize v xs) :=
  fillGreedy_bounded _ _ (giveBonus_bounded _ _ (clip_bounded _ _ h))

theorem sumQ_eq_of_keys {xs ys : List Item} (h : keys xs = keys ys) : sumQ xs = sumQ ys := by
  have : xs.map (·.q) = ys.map (·.q) := by
    have := congrArg (List.map Prod.snd) h
    simpa [keys, List.map_map, Function.comp_def] using this
  simp [sumQ, this]

/-- `finalize v` allocates exactly `v` shares if the orders have room for them. -/
theorem finalize_sum (v : Nat) (xs : List Item) (h : Bounded xs) (hv : v ≤ sumQ xs) :
    sumA (finalize v xs) = v := by
  let xs1 := clip v xs
  have b1 : Bounded xs1 := clip_bounded _ _ h
  have s1 : sumA xs1 ≤ v := clip_sum_le _ _
  have q1 : sumQ xs1 = sumQ xs := sumQ_eq_of_keys (clip_keys _ _)
  let xs2 := giveBonus (v - sumA xs1) xs1
  have b2 : Bounded xs2 := giveBonus_bounded _ _ b1
  have s2 : sumA xs2 ≤ v := by
    have := giveBonus_sum_le (v - sumA xs1) xs1
    show sumA (giveBonus (v - sumA xs1) xs1) ≤ v
    omega
  have q2 : sumQ xs2 = sumQ xs := by rw [sumQ_eq_of_keys (giveBonus_keys _ _), q1]
  have := fillGreedy_sum (v - sumA xs2) xs2 b2 (by omega)
  show sumA (fillGreedy (v - sumA xs2) xs2) = v
  omega

theorem keys_append (xs ys : List Item) : keys (xs ++ ys) = keys xs ++ keys ys := by
  simp [keys]

theorem bounded_append {xs ys : List Item} : Bounded (xs ++ ys) ↔ Bounded xs ∧ Bounded ys := by
  simp only [Bounded, List.mem_append]
  constructor
  · intro h; exact ⟨fun x hx => h x (.inl hx), fun x hx => h x (.inr hx)⟩
  · rintro ⟨h1, h2⟩ x (hx | hx)
    · exact h1 x hx
    · exact h2 x hx

/-- The orders and quantities of a list of auction orders. -/
def okeys (os : List AOrder) : List (OrderId × Nat) := os.map fun o => (o.id, o.qty)

theorem go_spec : ∀ (ls : List (List AOrder)) (r : Nat),
    keys (baseAllocation.go ls r).1 = okeys ls.flatten ∧ Bounded (baseAllocation.go ls r).1
  | [], _ => by simp [baseAllocation.go, okeys]
  | lvl :: rest, r => by
    have ih := go_spec rest (r - (lvl.map (·.qty)).sum)
    by_cases h1 : (lvl.map (·.qty)).sum ≤ r
    · simp only [baseAllocation.go, h1, ↓reduceIte]
      refine ⟨?_, ?_⟩
      · rw [keys_append, ih.1]; simp [keys, okeys, Function.comp_def]
      · rw [bounded_append]; exact ⟨by simp [Bounded], ih.2⟩
    · by_cases h2 : r = 0
      · subst h2
        have h1' : ¬(lvl.map (·.qty)).sum = 0 := by omega
        simp only [baseAllocation.go, h1, ↓reduceIte]
        refine ⟨?_, ?_⟩
        · simp [keys, okeys, Function.comp_def]
        · simp only [Bounded, List.map_append, List.mem_append, List.mem_map, List.mem_flatten]
          rintro x (⟨a, _, rfl⟩ | ⟨l, _, rfl⟩) <;> exact Nat.zero_le _
      · simp only [baseAllocation.go, h1, h2, ↓reduceIte]
        refine ⟨?_, ?_⟩
        · simp [keys, okeys, Function.comp_def]
        · rw [bounded_append]
          refine ⟨?_, ?_⟩
          rotate_left
          · simp only [Bounded, List.mem_map, List.mem_flatten]
            rintro _ ⟨o, _, rfl⟩
            exact Nat.zero_le _
          simp only [Bounded, List.mem_map]
          rintro x ⟨o, _, rfl⟩
          apply Nat.div_le_of_le_mul
          rw [Nat.mul_comm (List.map (·.qty) lvl).sum]
          exact Nat.mul_le_mul_left _ (by omega)

theorem flatten_groupByLimit : ∀ (l : List AOrder), (groupByLimit l).flatten = l
  | [] => rfl
  | x :: xs => by
    have ih := flatten_groupByLimit xs
    unfold groupByLimit
    split
    · rename_i g rest h
      rw [h] at ih
      split <;> simp_all
    · rename_i h
      rw [h] at ih
      simp_all

theorem levels_perm (isBuy : Bool) (ex : Array AOrder) : (levels isBuy ex).flatten.Perm ex.toList := by
  simp only [levels, flatten_groupByLimit]
  exact List.mergeSort_perm _ _

theorem withBonus_keys (xs : List Item) (f : Item → Bool) :
    keys (xs.map fun x => { x with bonus := f x }) = keys xs := by
  simp [keys, Function.comp_def]

theorem withBonus_bounded (xs : List Item) (f : Item → Bool) (h : Bounded xs) :
    Bounded (xs.map fun x => { x with bonus := f x }) := by
  simp only [Bounded, List.mem_map]
  rintro _ ⟨x, hx, rfl⟩
  exact h x hx

/-- What `allocate` returns, before `finalize`: the items of `baseAllocation`, possibly with
bonus marks. -/
theorem allocate_eq (isBuy : Bool) (ex : Array AOrder) (v : Nat) (g : Prng) :
    ∃ base, keys base = okeys (levels isBuy ex).flatten ∧ Bounded base ∧
      (allocate isBuy ex v g).1 = finalize v base := by
  have h := go_spec (levels isBuy ex) v
  unfold allocate baseAllocation
  generalize baseAllocation.go (levels isBuy ex) v = p at h ⊢
  obtain ⟨base, m⟩ := p
  cases m with
  | none => exact ⟨_, h.1, h.2, rfl⟩
  | some rr =>
    obtain ⟨r, rems⟩ := rr
    exact ⟨_, by rw [withBonus_keys]; exact h.1, withBonus_bounded _ _ h.2, rfl⟩

end Alloc

open Alloc Auction in
/-- **Allocation (§4.5, §5.7).** `allocate` lists every executable order exactly once with its
quantity (a permutation of the input), never allocates an order more than its remaining
quantity, and allocates exactly `v` shares in total whenever the executable orders hold at least
`v`. It does not prove the pro-rata rule of §4.5 itself: the last steps of `allocate` (`clip`,
`fillGreedy`) make the total exact whatever the pro-rata steps computed. `Invariants.checkStep`
recomputes §4.5 at run time and flags any top-up (`Auction.greedyTopUp`). -/
theorem allocate_spec (isBuy : Bool) (ex : Array Auction.AOrder) (v : Nat) (g : Prng) :
    let xs := (Auction.allocate isBuy ex v g).1
    (xs.map fun x => (x.id, x.q)).Perm (ex.toList.map fun o => (o.id, o.qty)) ∧
    (∀ x ∈ xs, x.a ≤ x.q) ∧
    (v ≤ (ex.toList.map (·.qty)).sum → (xs.map (·.a)).sum = v) := by
  obtain ⟨base, hk, hb, he⟩ := allocate_eq isBuy ex v g
  have hkeys : keys (Auction.allocate isBuy ex v g).1 = okeys (levels isBuy ex).flatten := by
    rw [he, finalize_keys, hk]
  have hperm := (levels_perm isBuy ex).map (fun o => (o.id, o.qty))
  refine ⟨?_, ?_, ?_⟩
  · show (keys _).Perm _
    rw [hkeys]; exact hperm
  · rw [he]; exact finalize_bounded v base hb
  · intro hv
    show sumA _ = v
    rw [he]
    apply finalize_sum v base hb
    have hq : sumQ base = ((levels isBuy ex).flatten.map (·.qty)).sum := by
      have := congrArg (List.map Prod.snd) hk
      simp only [keys, okeys, List.map_map, Function.comp_def] at this
      simp [sumQ, this]
    rw [hq, (((levels_perm isBuy ex).map (·.qty)).sum_nat)]
    exact hv

/-! ## Clearing price in the band (§4.4) -/

namespace Clearing
open Auction

/-- A segment within `[lo, hi]`. -/
def Within (lo hi : Nat) (s : Segment) : Prop := lo ≤ s.lo ∧ s.lo ≤ s.hi ∧ s.hi ≤ hi

theorem mkSeg_within (b : Band) (buys sells : Array AOrder) (lo hi : Nat) (h : b.lo ≤ b.hi) :
    Within b.lo b.hi (mkSeg b buys sells lo hi) := by
  simp only [Within, mkSeg]
  omega

theorem mkSegs_within (b : Band) (buys sells : Array AOrder) (h : b.lo ≤ b.hi) :
    ∀ (starts : List Nat), ∀ s ∈ mkSegs b buys sells starts, Within b.lo b.hi s
  | [] => by simp [mkSegs]
  | [lo] => by simp only [mkSegs, List.mem_singleton]; rintro s rfl; exact mkSeg_within _ _ _ _ _ h
  | lo :: next :: rest => by
    simp only [mkSegs, List.mem_cons]
    rintro s (rfl | hs)
    · exact mkSeg_within _ _ _ _ _ h
    · exact mkSegs_within b buys sells h (next :: rest) s (by simpa [mkSegs] using hs)

theorem segments_within (buys sells : Array AOrder) (band : Band) :
    ∀ s ∈ (segments buys sells band).toList,
      Within (normBand band).lo (normBand band).hi s := by
  intro s hs
  unfold segments at hs
  simp only at hs
  split at hs
  · simp at hs
  · rename_i h
    exact mkSegs_within _ _ _ (by omega) _ s (by simpa using hs)

theorem better_cases (ref a b : Nat) : better ref a b = a ∨ better ref a b = b := by
  unfold better
  simp only
  split
  · exact .inl rfl
  · split
    · exact .inr rfl
    · omega

theorem closestIn_within (ref : Nat) (s : Segment) (h : s.lo ≤ s.hi) :
    s.lo ≤ closestIn ref s ∧ closestIn ref s ≤ s.hi := by
  unfold closestIn
  split
  · omega
  · split <;> omega

/-- A fold that only ever picks one of its arguments stays within bounds its inputs respect. -/
theorem foldl_within (f : Nat → Segment → Nat) (g : Segment → Nat) (lo hi : Nat)
    (hf : ∀ m s, f m s = m ∨ f m s = g s) :
    ∀ (xs : List Segment) (init : Nat), lo ≤ init → init ≤ hi →
      (∀ s ∈ xs, lo ≤ g s ∧ g s ≤ hi) → lo ≤ xs.foldl f init ∧ xs.foldl f init ≤ hi
  | [], init, h1, h2, _ => ⟨h1, h2⟩
  | x :: xs, init, h1, h2, hx => by
    simp only [List.foldl_cons]
    have hgx := hx x (by simp)
    apply foldl_within f g lo hi hf xs
    · rcases hf init x with h | h <;> rw [h] <;> omega
    · rcases hf init x with h | h <;> rw [h] <;> omega
    · intro s hs; exact hx s (by simp [hs])

/-- The price `choose` returns lies within a bound that every segment respects. -/
theorem choose_within (segs : Array Segment) (ref lo hi : Nat)
    (hsegs : ∀ s ∈ segs.toList, Within lo hi s) (r : Clearing) (hr : choose segs ref = some r) :
    lo ≤ r.price ∧ r.price ≤ hi := by
  unfold choose at hr
  simp only at hr
  split at hr
  · exact absurd hr (by simp)
  · split at hr
    · exact absurd hr (by simp)
    · rename_i s1 _ hp1
      split at hr
      · exact absurd hr (by simp)
      · rename_i s0 rest hp2
        have hmem : ∀ s ∈ s0 :: rest, Within lo hi s := by
          intro s hs
          rw [← hp2] at hs
          exact hsegs s (List.mem_filter.mp (List.mem_filter.mp hs).1).1
        have h0 := hmem s0 (by simp)
        have hrest : ∀ s ∈ rest, Within lo hi s := fun s hs => hmem s (by simp [hs])
        simp only [Within] at h0
        split at hr
        · cases hr
          exact foldl_within (fun m s => max m s.hi) (·.hi) lo hi
            (fun m s => by simp only [Nat.max_def]; split <;> simp)
            rest s0.hi (by omega) (by omega)
            (fun s hs => by have := hrest s hs; simp only [Within] at this; omega)
        · split at hr
          · cases hr
            exact foldl_within (fun m s => min m s.lo) (·.lo) lo hi
              (fun m s => by simp only [Nat.min_def]; split <;> simp)
              rest s0.lo (by omega) (by omega)
              (fun s hs => by have := hrest s hs; simp only [Within] at this; omega)
          · cases hr
            have hc := closestIn_within ref s0 h0.2.1
            exact foldl_within (fun m s => better ref m (closestIn ref s)) (closestIn ref) lo hi
              (fun m s => better_cases ref m (closestIn ref s))
              rest _ (by omega) (by omega)
              (fun s hs => by
                have := hrest s hs
                simp only [Within] at this
                have := closestIn_within ref s this.2.1
                omega)

end Clearing

open Clearing in
/-- **The clearing price lies in the band (§4.4, §5.7).** Whatever `clearingPrice` returns lies
within the candidate range: the band normalised to valid prices `[roundUp lo, roundDown hi]`. -/
theorem clearingPrice_in_band (buys sells : Array Auction.AOrder) (band : Band) (ref : Nat)
    (r : Auction.Clearing) (h : Auction.clearingPrice buys sells band ref = some r) :
    (Auction.normBand band).lo ≤ r.price ∧ r.price ≤ (Auction.normBand band).hi :=
  choose_within _ ref _ _ (segments_within buys sells band) r h

/-! ## Fills conserve cash and shares (I1, I2) -/

namespace Conservation
open Std

/-- `Σ w h` over the holders of a map. -/
def sumOver (w : Holder → Int) (t : TreeMap HolderId Holder) : Int :=
  t.foldl (fun acc _ h => acc + w h) 0

theorem foldl_shift (w : Holder → Int) :
    ∀ (l : List (HolderId × Holder)) (a c : Int),
      l.foldl (fun acc p => acc + w p.2) (a + c) = l.foldl (fun acc p => acc + w p.2) a + c
  | [], _, _ => rfl
  | p :: l, a, c => by
    simp only [List.foldl_cons]
    rw [show a + c + w p.2 = (a + w p.2) + c by omega]
    exact foldl_shift w l _ c

theorem sumOver_toList (w : Holder → Int) (t : TreeMap HolderId Holder) :
    sumOver w t = t.toList.foldl (fun acc p => acc + w p.2) 0 := by
  simp [sumOver, TreeMap.foldl_eq_foldl_toList]

theorem sumOver_insert (w : Holder → Int) (t : TreeMap HolderId Holder) (k : HolderId) (x : Holder) :
    sumOver w (t.insert k x) =
      (t.toList.filter (fun p => ¬(k == p.1))).foldl (fun acc p => acc + w p.2) 0 + w x := by
  rw [sumOver_toList]
  rw [(TreeMap.toList_insert_perm (t := t) (k := k) (v := x)).foldl_eq'
      (fun _ _ _ _ z => by omega)]
  simp only [List.foldl_cons]
  rw [show (0 : Int) + w x = 0 + w x from rfl, foldl_shift]

theorem sumOver_equiv (w : Holder → Int) {t₁ t₂ : TreeMap HolderId Holder} (h : t₁.Equiv t₂) :
    sumOver w t₁ = sumOver w t₂ := by
  unfold sumOver
  exact TreeMap.Equiv.foldl_eq h

/-- Changing one holder changes the sum by the change of that holder's term. -/
theorem sumOver_modify (w : Holder → Int) (t : TreeMap HolderId Holder) (k : HolderId)
    (f : Holder → Holder) (v : Holder) (hv : t[k]? = some v) :
    sumOver w (t.modify k f) = sumOver w t - w v + w (f v) := by
  have e1 : (t.modify k f).Equiv (t.insert k (f v)) := by
    apply TreeMap.Equiv.of_forall_constGet?_eq
    intro k'
    rw [TreeMap.getElem?_modify, TreeMap.getElem?_insert]
    split <;> simp_all
  have e2 : t.Equiv (t.insert k v) := by
    apply TreeMap.Equiv.of_forall_constGet?_eq
    intro k'
    rw [TreeMap.getElem?_insert]
    split
    · rename_i h
      have : k = k' := Std.LawfulEqCmp.eq_of_compare h
      subst this; exact hv
    · rfl
  rw [sumOver_equiv w e1, sumOver_equiv w e2, sumOver_insert, sumOver_insert]
  omega

theorem modify_some (t : TreeMap HolderId Holder) (k k' : HolderId) (f : Holder → Holder)
    (h : ∃ v, t[k]? = some v) : ∃ v, (t.modify k' f)[k]? = some v := by
  obtain ⟨v, hv⟩ := h
  rw [TreeMap.getElem?_modify]
  split
  · rename_i hc
    have : k' = k := Std.LawfulEqCmp.eq_of_compare hc
    subst this
    exact ⟨f v, by simp [hv]⟩
  · exact ⟨v, hv⟩

/-- `apply` of a fill changes the holders by the two updates of §4.8: the filled holder's, then
the bank's fee income. -/
theorem holders_apply_fill (s : WorldState) (seq : Nat) (time : Time) (id : OrderId)
    (h : HolderId) (sym : Symbol) (side : Side) (p q fee iss rel : Nat) :
    (s.apply ⟨seq, time, .fill id h sym side p q fee iss rel⟩).holders =
      (s.holders.modify h (Holder.applyFill side sym p q fee iss rel)).modify HolderId.bank
        (Holder.creditCash (fee + iss)) := by
  simp only [WorldState.apply, WorldState.applyBody, WorldState.modifyHolder]
  repeat' split
  all_goals simp [WorldState.dropOrder, WorldState.modifyInstrument, WorldState.modifyCompany]
  all_goals (try split) <;> simp

/-- The cash a fill moves out of the players' and into the bank's hands, net: a buy fill takes
`p·q` (its fee goes to the bank), a sell fill brings `p·q`. -/
def cashDelta (side : Side) (p q iss : Nat) : Int :=
  match side with
  | .buy => -((p * q : Nat) : Int) + iss
  | .sell => ((p * q : Nat) : Int)

theorem applyFill_cash (side : Side) (sym : Symbol) (p q fee iss rel : Nat) (H : Holder) :
    (Holder.applyFill side sym p q fee iss rel H).cash =
      H.cash + cashDelta side p q iss - fee - iss := by
  cases side <;> simp only [Holder.applyFill, Holder.setPosition, Holder.setReserved, cashDelta]
  all_goals (repeat' split)
  all_goals (try simp only [Int.natCast_mul]) <;> omega

theorem totalCash_eq (s : WorldState) : Invariants.totalCash s = sumOver (·.cash) s.holders := rfl

/-- One fill changes the total cash by `cashDelta`. -/
theorem totalCash_apply_fill (s : WorldState) (seq : Nat) (time : Time) (id : OrderId)
    (h : HolderId) (sym : Symbol) (side : Side) (p q fee iss rel : Nat)
    (hh : ∃ v, s.holders[h]? = some v) (hb : ∃ v, s.holders[HolderId.bank]? = some v) :
    Invariants.totalCash (s.apply ⟨seq, time, .fill id h sym side p q fee iss rel⟩) =
      Invariants.totalCash s + cashDelta side p q iss := by
  rw [totalCash_eq, totalCash_eq, holders_apply_fill]
  obtain ⟨H, hH⟩ := hh
  obtain ⟨B, hB⟩ := modify_some s.holders HolderId.bank h
    (Holder.applyFill side sym p q fee iss rel) hb
  rw [sumOver_modify _ _ _ _ B hB, sumOver_modify _ _ _ _ H hH, applyFill_cash]
  simp only [Holder.creditCash]
  omega

/-- **A fill pair preserves I1 (§5.7).** Applying the buyer's fill and then the seller's fill of
one execution (same price and quantity; buy fills carry no issue fee) leaves the sum of all
cash unchanged, whatever the fees. -/
theorem totalCash_apply_fill_pair (s : WorldState) (seq₁ seq₂ : Nat) (t₁ t₂ : Time)
    (bid sid : OrderId) (b sl : HolderId) (sym : Symbol) (p q fb fs is rb rs : Nat)
    (hb : ∃ v, s.holders[b]? = some v) (hs : ∃ v, s.holders[sl]? = some v)
    (hbank : ∃ v, s.holders[HolderId.bank]? = some v) :
    Invariants.totalCash ((s.apply ⟨seq₁, t₁, .fill bid b sym .buy p q fb 0 rb⟩).apply
        ⟨seq₂, t₂, .fill sid sl sym .sell p q fs is rs⟩) = Invariants.totalCash s := by
  have keep : ∀ k : HolderId, (∃ v, s.holders[k]? = some v) →
      ∃ v, (s.apply ⟨seq₁, t₁, .fill bid b sym .buy p q fb 0 rb⟩).holders[k]? = some v := by
    intro k hk
    rw [holders_apply_fill]
    exact modify_some _ _ _ _ (modify_some _ _ _ _ hk)
  rw [totalCash_apply_fill _ _ _ _ _ _ _ _ _ _ _ _ (keep _ hs) (keep _ hbank),
    totalCash_apply_fill _ _ _ _ _ _ _ _ _ _ _ _ hb hbank]
  simp only [cashDelta, Int.natCast_zero, Int.add_zero]
  omega

theorem cmp_eq_iff (a b : String) : compare a b = .eq ↔ a = b :=
  ⟨Std.LawfulEqCmp.eq_of_compare, fun h => h ▸ Std.ReflCmp.compare_self⟩

theorem position_setPosition (h : Holder) (sym X : Symbol) (n : Nat) :
    (h.setPosition sym n).position X = if sym = X then n else h.position X := by
  unfold Holder.setPosition Holder.position
  split
  · rename_i hn
    simp only [TreeMap.getD_erase, cmp_eq_iff]
    split <;> simp_all
  · simp only [TreeMap.getD_insert, cmp_eq_iff]

theorem position_setReserved (h : Holder) (sym X : Symbol) (n : Nat) :
    (h.setReserved sym n).position X = h.position X := by
  unfold Holder.setReserved; split <;> rfl

/-- The shares a fill moves in symbol `X`. -/
def sharesDelta (side : Side) (sym X : Symbol) (q : Nat) : Int :=
  if sym = X then (match side with | .buy => (q : Int) | .sell => -(q : Int)) else 0

theorem applyFill_position (side : Side) (sym X : Symbol) (p q fee iss rel : Nat) (H : Holder)
    (hq : side = .sell → q ≤ H.position sym) :
    ((Holder.applyFill side sym p q fee iss rel H).position X : Int) =
      H.position X + sharesDelta side sym X q := by
  cases side <;> simp only [Holder.applyFill, position_setReserved, position_setPosition,
    sharesDelta]
  all_goals simp only [Holder.position] at *
  all_goals split <;> (try subst_vars) <;> simp_all <;> omega

theorem totalShares_eq (s : WorldState) (X : Symbol) :
    (Invariants.totalShares s X : Int) = sumOver (fun h => (h.position X : Int)) s.holders := by
  simp only [Invariants.totalShares, sumOver, TreeMap.foldl_eq_foldl_toList]
  generalize s.holders.toList = l
  suffices ∀ (a : Nat), ((l.foldl (fun acc p => acc + p.2.position X) a : Nat) : Int) =
      l.foldl (fun acc p => acc + (p.2.position X : Int)) (a : Int) by
    simpa using this 0
  induction l with
  | nil => intro a; rfl
  | cons x l ih => intro a; simp only [List.foldl_cons]; rw [ih]; simp

theorem mono_modify (t : TreeMap HolderId Holder) (k' k : HolderId) (sym : Symbol)
    (f : Holder → Holder) (hf : ∀ S, S.position sym ≤ (f S).position sym) (S : Holder)
    (h : t[k]? = some S) :
    ∃ S₁, (t.modify k' f)[k]? = some S₁ ∧ S.position sym ≤ S₁.position sym := by
  rw [TreeMap.getElem?_modify]
  split
  · rename_i hc
    have : k' = k := Std.LawfulEqCmp.eq_of_compare hc
    subst this
    exact ⟨f S, by simp [h], hf S⟩
  · exact ⟨S, h, Nat.le_refl _⟩

/-- One fill changes the total number of shares of `X` by `sharesDelta`. -/
theorem totalShares_apply_fill (s : WorldState) (seq : Nat) (time : Time) (id : OrderId)
    (h : HolderId) (sym X : Symbol) (side : Side) (p q fee iss rel : Nat) (H : Holder)
    (hh : s.holders[h]? = some H) (hb : ∃ v, s.holders[HolderId.bank]? = some v)
    (hq : side = .sell → q ≤ H.position sym) :
    (Invariants.totalShares (s.apply ⟨seq, time, .fill id h sym side p q fee iss rel⟩) X : Int) =
      Invariants.totalShares s X + sharesDelta side sym X q := by
  rw [totalShares_eq, totalShares_eq, holders_apply_fill]
  obtain ⟨B, hB⟩ := modify_some s.holders HolderId.bank h
    (Holder.applyFill side sym p q fee iss rel) hb
  rw [sumOver_modify _ _ _ _ B hB, sumOver_modify _ _ _ _ H hh, applyFill_position _ _ _ _ _ _ _ _ _ hq]
  simp only [Holder.creditCash, Holder.position]
  omega

/-- **A fill pair preserves I2 (§5.7).** Applying the buyer's fill and then the seller's fill of
one execution leaves the total number of shares of every AG unchanged, provided the seller holds
the shares it delivers (which its reservation guarantees, I3–I4). -/
theorem totalShares_apply_fill_pair (s : WorldState) (seq₁ seq₂ : Nat) (t₁ t₂ : Time)
    (bid sid : OrderId) (b sl : HolderId) (sym X : Symbol) (p q fb fs is rb rs : Nat)
    (B S : Holder) (hb : s.holders[b]? = some B) (hs : s.holders[sl]? = some S)
    (hbank : ∃ v, s.holders[HolderId.bank]? = some v) (hq : q ≤ S.position sym) :
    Invariants.totalShares ((s.apply ⟨seq₁, t₁, .fill bid b sym .buy p q fb 0 rb⟩).apply
        ⟨seq₂, t₂, .fill sid sl sym .sell p q fs is rs⟩) X = Invariants.totalShares s X := by
  let s₁ := s.apply ⟨seq₁, t₁, .fill bid b sym .buy p q fb 0 rb⟩
  have hbank₁ : ∃ v, s₁.holders[HolderId.bank]? = some v := by
    show ∃ v, (s.apply _).holders[HolderId.bank]? = some v
    rw [holders_apply_fill]; exact modify_some _ _ _ _ (modify_some _ _ _ _ hbank)
  -- the seller after the buyer's fill: it holds at least as many shares of `sym` as before
  have hs₁ : ∃ S₁, s₁.holders[sl]? = some S₁ ∧ q ≤ S₁.position sym := by
    show ∃ S₁, (s.apply _).holders[sl]? = some S₁ ∧ _
    rw [holders_apply_fill]
    obtain ⟨S', h1, h1'⟩ := mono_modify s.holders b sl sym
      (Holder.applyFill .buy sym p q fb 0 rb) (fun S' => by
      have := applyFill_position .buy sym sym p q fb 0 rb S' (by simp)
      simp only [sharesDelta, ite_true] at this
      omega) S hs
    obtain ⟨S'', h2, h2'⟩ := mono_modify _ HolderId.bank sl sym
      (Holder.creditCash (fb + 0)) (fun S' => by
      simp [Holder.creditCash, Holder.position]) S' h1
    exact ⟨S'', h2, by omega⟩
  obtain ⟨S₁, hS₁, hq₁⟩ := hs₁
  have e2 := totalShares_apply_fill s₁ seq₂ t₂ sid sl sym X .sell p q fs is rs S₁ hS₁ hbank₁
    (fun _ => hq₁)
  have e1 := totalShares_apply_fill s seq₁ t₁ bid b sym X .buy p q fb 0 rb B hb hbank (by simp)
  have : (Invariants.totalShares (s₁.apply ⟨seq₂, t₂, .fill sid sl sym .sell p q fs is rs⟩) X : Int)
      = Invariants.totalShares s X := by
    rw [e2]; show (Invariants.totalShares (s.apply _) X : Int) + _ = _
    rw [e1]; simp only [sharesDelta]; split <;> omega
  exact_mod_cast this

/-! ### Transfers, bonds and liquidation in kind (§3.7, §3.10) -/

/-- Two changes of cash, `−a` at `k₁` and `+a` at `k₂`, leave the total unchanged. -/
theorem sumOver_cash_move (t : TreeMap HolderId Holder) (k₁ k₂ : HolderId) (a : Int)
    (f g : Holder → Holder) (hf : ∀ h, (f h).cash = h.cash - a) (hg : ∀ h, (g h).cash = h.cash + a)
    (h₁ : ∃ v, t[k₁]? = some v) (h₂ : ∃ v, t[k₂]? = some v) :
    sumOver (·.cash) ((t.modify k₁ f).modify k₂ g) = sumOver (·.cash) t := by
  obtain ⟨V₁, hV₁⟩ := h₁
  obtain ⟨V₂, hV₂⟩ := modify_some t k₂ k₁ f h₂
  rw [sumOver_modify _ _ _ _ V₂ hV₂, sumOver_modify _ _ _ _ V₁ hV₁, hf, hg]
  omega

/-- **A cash transfer preserves I1.** -/
theorem totalCash_apply_transfer (s : WorldState) (seq : Nat) (time : Time) (src dst : HolderId)
    (amt : Nat) (r : TransferReason) (hs : ∃ v, s.holders[src]? = some v)
    (hd : ∃ v, s.holders[dst]? = some v) :
    Invariants.totalCash (s.apply ⟨seq, time, .cashTransferred src dst amt r⟩) =
      Invariants.totalCash s := by
  rw [totalCash_eq, totalCash_eq]
  simp only [WorldState.apply, WorldState.applyBody, WorldState.modifyHolder]
  split <;> exact sumOver_cash_move _ _ _ amt _ _ (fun _ => rfl) (fun _ => rfl) hs hd

/-- **Buying a bond preserves I1**: the principal moves to the bank. -/
theorem totalCash_apply_bondBought (s : WorldState) (seq : Nat) (time : Time) (h : HolderId)
    (b : Bond) (hh : ∃ v, s.holders[h]? = some v) (hb : ∃ v, s.holders[HolderId.bank]? = some v) :
    Invariants.totalCash (s.apply ⟨seq, time, .bondBought h b⟩) = Invariants.totalCash s := by
  rw [totalCash_eq, totalCash_eq]
  exact sumOver_cash_move _ _ _ b.principal _ _ (fun _ => rfl)
    (fun _ => by simp [Holder.creditCash]) hh hb

/-- **Redeeming a bond preserves I1**: the bank pays the holder. -/
theorem totalCash_apply_bondRedeemed (s : WorldState) (seq : Nat) (time : Time) (h : HolderId)
    (id : BondId) (r : RedemptionReason) (amt : Nat) (hh : ∃ v, s.holders[h]? = some v)
    (hb : ∃ v, s.holders[HolderId.bank]? = some v) :
    Invariants.totalCash (s.apply ⟨seq, time, .bondRedeemed h id r amt⟩) = Invariants.totalCash s := by
  rw [totalCash_eq, totalCash_eq]
  simp only [WorldState.apply, WorldState.applyBody, WorldState.modifyHolder]
  split <;>
    exact sumOver_cash_move s.holders h HolderId.bank (-(amt : Int)) _ _
      (fun x => by simp only; omega) (fun x => by simp only; omega) hh hb
/-- Changing one holder's term by `−a` and another's (or the same one's, afterwards) by `+a` leaves
a sum over the holders unchanged. -/
theorem sumOver_move (w : Holder → Int) (t : TreeMap HolderId Holder) (k₁ k₂ : HolderId) (a : Int)
    (f g : Holder → Holder) (V₁ : Holder) (h₁ : t[k₁]? = some V₁) (hf : w (f V₁) = w V₁ - a)
    (hg : ∀ h, w (g h) = w h + a) (h₂ : ∃ v, t[k₂]? = some v) :
    sumOver w ((t.modify k₁ f).modify k₂ g) = sumOver w t := by
  obtain ⟨V₂, hV₂⟩ := modify_some t k₂ k₁ f h₂
  rw [sumOver_modify _ _ _ _ V₂ hV₂, sumOver_modify _ _ _ _ V₁ h₁, hf, hg]
  omega

/-- **Moving shares between holders preserves I2** (the distribution in kind of §3.10), provided
the source holds them. -/
theorem totalShares_apply_sharesTransferred (s : WorldState) (seq : Nat) (time : Time)
    (src dst : HolderId) (sym X : Symbol) (q : Nat) (S : Holder) (hs : s.holders[src]? = some S)
    (hd : ∃ v, s.holders[dst]? = some v) (hq : q ≤ S.position sym) :
    Invariants.totalShares (s.apply ⟨seq, time, .sharesTransferred src dst sym q⟩) X =
      Invariants.totalShares s X := by
  have : (Invariants.totalShares (s.apply ⟨seq, time, .sharesTransferred src dst sym q⟩) X : Int) =
      Invariants.totalShares s X := by
    rw [totalShares_eq, totalShares_eq]
    exact sumOver_move (fun h => (h.position X : Int)) s.holders src dst
      (if sym = X then (q : Int) else 0) _ _ S hs
      (by
        show ((S.setPosition sym (S.position sym - q)).position X : Int) = _
        rw [position_setPosition]
        by_cases h : sym = X
        · subst h; simp only [ite_true]; omega
        · simp [h])
      (fun H => by
        show ((H.setPosition sym (H.position sym + q)).position X : Int) = _
        rw [position_setPosition]
        by_cases h : sym = X
        · subst h; simp
        · simp [h])
      hd
  exact_mod_cast this
end Conservation

/-! ## Bonds (§3.7) -/

theorem toNat_md (m : Nat) (d : Int) (hd : 0 ≤ d) : ((m : Int) * d).toNat = m * d.toNat := by
  rw [Int.toNat_mul (by omega) hd]; simp

theorem toNat_pos (d : Int) (hd : 0 < d) : 0 < d.toNat := by
  have := Int.toNat_of_nonneg (Int.le_of_lt hd); omega

theorem bond_elapsed_le (b : Bond) (d : Int) (t : Time) (hd : 0 ≤ d) :
    (min (t - b.boughtAt) (b.maturityDays * d)).toNat ≤ b.maturityDays * d.toNat := by
  rw [← toNat_md _ _ hd]
  exact Int.toNat_le_toNat (by omega)

/-- A bond is never worth more than its payout at maturity. -/
theorem bond_value_le_payout (b : Bond) (d : Int) (t : Time) (hd : 0 < d) :
    b.valueAt d t ≤ b.payout := by
  unfold Bond.valueAt Bond.payout
  dsimp only
  apply Nat.add_le_add_left
  calc b.principal * b.rateBpsPerDay * (min (t - b.boughtAt) (↑b.maturityDays * d)).toNat / (10000 * d.toNat)
      ≤ b.principal * b.rateBpsPerDay * (b.maturityDays * d.toNat) / (10000 * d.toNat) :=
        Nat.div_le_div_right (Nat.mul_le_mul_left _ (bond_elapsed_le b d t (by omega)))
    _ = b.principal * b.rateBpsPerDay * b.maturityDays / 10000 := by
        rw [← Nat.mul_assoc, Nat.mul_div_mul_right _ _ (toNat_pos d hd)]

/-- At and after maturity a bond is worth exactly its payout. -/
theorem bond_value_at_maturity (b : Bond) (d : Int) (t : Time) (hd : 0 < d)
    (ht : b.maturesAt d ≤ t) : b.valueAt d t = b.payout := by
  simp only [Bond.maturesAt] at ht
  unfold Bond.valueAt Bond.payout
  dsimp only
  have hmin : min (t - b.boughtAt) (↑b.maturityDays * d) = ↑b.maturityDays * d := by
    simp only [Time] at *; omega
  rw [hmin, toNat_md _ _ (by omega), ← Nat.mul_assoc, Nat.mul_div_mul_right _ _ (toNat_pos d hd)]

/-- A bond's value grows with time. -/
theorem bond_value_mono (b : Bond) (d : Int) {t₁ t₂ : Time} (h : t₁ ≤ t₂) :
    b.valueAt d t₁ ≤ b.valueAt d t₂ := by
  unfold Bond.valueAt
  dsimp only
  apply Nat.add_le_add_left
  apply Nat.div_le_div_right
  apply Nat.mul_le_mul_left
  exact Int.toNat_le_toNat (by simp only [Time] at *; omega)

/-- An early redemption never pays more than the principal. -/
theorem bond_early_le_principal (b : Bond) (p : Bps) : b.earlyAmount p ≤ b.principal := by
  unfold Bond.earlyAmount; omega

/-! ## Dividends (§3.6.1) and liquidation (§3.10) -/

/-- The withholding tax never exceeds the gross dividend (for rates up to 100 %). -/
theorem tax_le_gross (gross : Nat) (bps : Bps) (h : bps ≤ 10000) : bpsCeil gross bps ≤ gross := by
  simp only [bpsCeil, ceilDiv, show (10000 : Nat) ≠ 0 by decide, ite_false]
  have : gross * bps ≤ gross * 10000 := Nat.mul_le_mul_left _ h
  have := (Nat.div_lt_iff_lt_mul (k := 10000) (x := gross * bps + 10000 - 1) (y := gross + 1) (by decide)).2
    (by rw [Nat.add_mul]; omega)
  omega

theorem add_div_le (a b c : Nat) : a / c + b / c ≤ (a + b) / c := by
  rcases Nat.eq_zero_or_pos c with h0 | h0
  · simp [h0]
  · apply (Nat.le_div_iff_mul_le h0).2
    rw [Nat.add_mul]
    exact Nat.add_le_add (Nat.div_mul_le_self a c) (Nat.div_mul_le_self b c)

/-- **Liquidation shares (§3.10 step 3).** Giving each of the holders of `ps` (together at most
`O` shares) `⌊c · p / O⌋` never hands out more than `c`: the remainder for the bank is never
negative. This holds for the cash and for every holding distributed in kind. -/
theorem distribution_le (c O : Nat) (ps : List Nat) (h : ps.sum ≤ O) :
    (ps.map fun p => c * p / O).sum ≤ c := by
  have key : ∀ (qs : List Nat), (qs.map fun p => c * p / O).sum ≤ c * qs.sum / O := by
    intro qs
    induction qs with
    | nil => simp
    | cons q qs ih =>
      simp only [List.map_cons, List.sum_cons]
      calc c * q / O + (qs.map fun p => c * p / O).sum ≤ c * q / O + c * qs.sum / O :=
            Nat.add_le_add_left ih _
        _ ≤ (c * q + c * qs.sum) / O := add_div_le _ _ _
        _ = c * (q + qs.sum) / O := by rw [Nat.mul_add]
  calc (ps.map fun p => c * p / O).sum ≤ c * ps.sum / O := key ps
    _ ≤ c * O / O := Nat.div_le_div_right (Nat.mul_le_mul_left _ h)
    _ ≤ c := by
      rcases Nat.eq_zero_or_pos O with h0 | h0
      · simp [h0]
      · exact Nat.le_of_eq (Nat.mul_div_cancel _ h0)

/-! ## Valuation (§3.4.2) -/

/-- The floor is at most the previous book value, and with `maxMarkdownBps = 0` it is the book
value: a mark below book then never lowers a valuation. -/
theorem markdownFloor_le (d b : Nat) : Valuation.markdownFloor d b ≤ b := by
  unfold Valuation.markdownFloor
  apply Nat.div_le_of_le_mul
  rw [Nat.mul_comm 10000]
  exact Nat.mul_le_mul_left _ (Nat.sub_le _ _)

theorem markdownFloor_zero (b : Nat) : Valuation.markdownFloor 0 b = b := by
  simp [Valuation.markdownFloor]

/-- The cap is at least the previous book value, and with `maxMarkupBps = 0` it is the book value. -/
theorem le_markupCap (u b : Nat) : b ≤ Valuation.markupCap u b := by
  unfold Valuation.markupCap
  apply (Nat.le_div_iff_mul_le (by decide)).mpr
  exact Nat.mul_le_mul_left _ (Nat.le_add_right _ _)

theorem markupCap_zero (b : Nat) : Valuation.markupCap 0 b = b := by
  simp [Valuation.markupCap]

/-- Holdings are valued at least `maxMarkdownBps` below the previous book value. -/
theorem valuationPrice_ge_floor (d u mark markPrev : Nat) (bvps : Int) :
    Valuation.markdownFloor d bvps.toNat ≤ Valuation.valuationPrice d u mark markPrev bvps :=
  Nat.le_max_left _ _

/-- **The markup cap.** However high a mark is pumped, holdings are valued at most `maxMarkupBps`
above the issuer's previous book value. -/
theorem valuationPrice_le_markup (d u mark markPrev : Nat) (bvps : Int) :
    Valuation.valuationPrice d u mark markPrev bvps ≤ Valuation.markupCap u bvps.toNat :=
  Nat.max_le.mpr ⟨Nat.le_trans (markdownFloor_le d _) (le_markupCap u _), Nat.min_le_right _ _⟩

/-- Holdings are never valued above both the mark an hour ago (`markPrev`) and the previous book
value: a mark above book counts only as far as the mark an hour ago also reached it. -/
theorem valuationPrice_le_prev (d u mark markPrev : Nat) (bvps : Int) :
    Valuation.valuationPrice d u mark markPrev bvps ≤ max markPrev bvps.toNat :=
  Nat.max_le.mpr ⟨Nat.le_trans (markdownFloor_le d _) (Nat.le_max_right _ _),
    Nat.le_trans (Nat.min_le_left _ _) (Nat.min_le_right _ _)⟩

/-- **A mark an hour ago that does not count values at book.** If `markPrev` is at most the
previous book value (in particular `0`, which `markPrevOf` gives unless volume set both the mark
and the mark an hour ago), holdings are valued at most at `max(floor, BVPS_prev) = BVPS_prev`. -/
theorem valuationPrice_stale (d u mark markPrev : Nat) (bvps : Int) (h : markPrev ≤ bvps.toNat) :
    Valuation.valuationPrice d u mark markPrev bvps ≤
      max (Valuation.markdownFloor d bvps.toNat) bvps.toNat := by
  have := valuationPrice_le_prev d u mark markPrev bvps
  rw [Nat.max_eq_right h] at this
  exact Nat.le_trans this (Nat.le_max_right _ _)

/-- The mark an hour ago counts (is not `0`) only if it is the mark of a valuation point before
`t` whose mark volume set. -/
theorem markBefore_set (history : Array (Time × Nat × Bool)) (t : Time)
    (h : Valuation.markBefore history t ≠ 0) :
    ∃ u, u < t ∧ (u, Valuation.markBefore history t, true) ∈ history := by
  revert h
  unfold Valuation.markBefore
  split
  · rename_i u x hb
    intro _
    have hm := Array.mem_of_back? hb
    rw [Array.mem_filter] at hm
    exact ⟨u, by simpa using hm.2, hm.1⟩
  · intro h
    exact absurd rfl h

/-- **A single window with volume does not count above book.** If the last valuation point before
`t` had a stale mark (it was not set by volume in its window), the mark an hour ago is `0`. -/
theorem markBefore_stale (history : Array (Time × Nat × Bool)) (t : Time) (u : Time) (x : Nat)
    (h : (history.filter (·.1 < t)).back? = some (u, x, false)) :
    Valuation.markBefore history t = 0 := by
  simp [Valuation.markBefore, h]

/-- Holdings are never valued above both the mark and the previous book value. -/
theorem valuationPrice_le_max (d u mark markPrev : Nat) (bvps : Int) :
    Valuation.valuationPrice d u mark markPrev bvps ≤ max mark bvps.toNat :=
  Nat.max_le.mpr ⟨Nat.le_trans (markdownFloor_le d _) (Nat.le_max_right _ _),
    Nat.le_trans (Nat.min_le_left _ _) (Nat.le_trans (Nat.min_le_left _ _) (Nat.le_max_left _ _))⟩

/-- **Partial mark-to-market.** A mark between the floor and the previous book value counts
exactly, and so does a mark above book that the mark an hour ago also reached, up to the cap. -/
theorem valuationPrice_of_le (d u mark markPrev : Nat) (bvps : Int)
    (hf : Valuation.markdownFloor d bvps.toNat ≤ mark) (hp : mark ≤ max markPrev bvps.toNat)
    (hc : mark ≤ Valuation.markupCap u bvps.toNat) :
    Valuation.valuationPrice d u mark markPrev bvps = mark := by
  dsimp only [Valuation.valuationPrice]
  rw [Nat.min_eq_left hp, Nat.min_eq_left hc]
  exact Nat.max_eq_right hf

/-- By default (`maxMarkdownBps = 0`) a mark below the previous book value never lowers a
valuation. -/
theorem valuationPrice_ge_bvps (u mark markPrev : Nat) (bvps : Int) :
    bvps.toNat ≤ Valuation.valuationPrice 0 u mark markPrev bvps := by
  have h := valuationPrice_ge_floor 0 u mark markPrev bvps
  rwa [markdownFloor_zero] at h

/-- With `maxMarkupBps = 0`, holdings are never valued above the issuer's previous book value,
and the price is `min(BVPS_prev, max(mark, floor))`, the rule of rules version 2. -/
theorem valuationPrice_markup_zero (d mark markPrev : Nat) (bvps : Int) :
    Valuation.valuationPrice d 0 mark markPrev bvps =
      min bvps.toNat (max mark (Valuation.markdownFloor d bvps.toNat)) := by
  have hf := markdownFloor_le d bvps.toNat
  dsimp only [Valuation.valuationPrice]
  rw [markupCap_zero]
  have hm : min (min mark (max markPrev bvps.toNat)) bvps.toNat = min mark bvps.toNat := by
    rw [Nat.min_assoc, Nat.min_eq_right (Nat.le_max_right _ _)]
  rw [hm]
  omega

/-- Without a floor and with `maxMarkupBps = 0`, `v = min(mark, BVPS_prev)`, the rule of the first
version: holdings are never valued above the mark either. -/
theorem valuationPrice_book_le_mark (mark markPrev : Nat) (bvps : Int) :
    Valuation.valuationPrice 10000 0 mark markPrev bvps ≤ mark := by
  rw [valuationPrice_markup_zero]
  simp only [Valuation.markdownFloor, Nat.min_self, Nat.sub_self, Nat.mul_zero, Nat.zero_div,
    Nat.max_zero]
  exact Nat.min_le_right _ _

/-! ## Circular cross-holdings (§3.4.2, §3.9 rule 2a)

A valuation point values every AG's holdings of other AGs at the valuation price, which depends
on the issuer's book value of the previous point. Seen as a map from the AGs' NAVs at one point to
those at the next, cross-holdings pass on `Σ_Y held Y · v Y`. The theorems below show that this is
less than the AGs' total NAV, by the factor `K / D` with `K = maxCrossHoldingBps · (10 000 +
maxMarkupBps)` and `D = (10 000 − maxTreasuryBps) · 10 000` (`K < D` is what
`WorldConfig.validate` requires), however the holdings are arranged and however far the marks are
pumped, so the total NAV, and with it every book value, stays bounded when no new money comes in.
-/

/-- An issuer `Y` at a valuation point: `held` of its shares are held by other AGs, it has `issued`
shares of which `out` are outstanding, `nav` is its NAV and `b` its BVPS at the previous point, and
`mark`, `markPrev` are its mark and mark an hour ago. -/
structure CrossIssuer where
  held : Nat
  issued : Nat
  out : Nat
  nav : Nat
  b : Nat
  mark : Nat
  markPrev : Nat

/-- What the engine guarantees of an issuer: rule 2a, `held · 10 000 ≤ issued · maxCrossHoldingBps`
(I8; `crossHeld` also counts open buy orders, so it bounds `held`); the treasury limit,
`treasury · 10 000 ≤ issued · maxTreasuryBps`, so `(10 000 − τ) · issued ≤ 10 000 · out`; and
`b = ⌊nav / out⌋`, so `b · out ≤ nav`.

The engine guarantees this with `held` at the next point but `issued`, `out` and `nav` at the
point `b` was computed, except in two cases. If `Y` issues shares between the two points and AGs
buy them, `held` is bounded by the larger `issued` of the next point: for that step the factor is
up to `issued' / issued ≤ 1 + maxIssueBpsPer7Days / 10 000` times larger (1.1 with the defaults).
The issue limit caps these factors at that much over any 7 days together, so the total stays
bounded and does not compound. If `Y`'s NAV is negative, its BVPS is floored at 1 cent and `b · out ≤ nav` fails, but
its holders count at most `held · 1.1` cents of it, a negligible amount. -/
def CrossIssuer.Ok (α τ : Nat) (y : CrossIssuer) : Prop :=
  y.held * 10000 ≤ y.issued * α ∧ (10000 - τ) * y.issued ≤ 10000 * y.out ∧ y.b * y.out ≤ y.nav

/-- The value that the AGs' holdings of `Y` add to their NAVs, at the valuation price of §3.4.2. -/
def CrossIssuer.value (d u : Nat) (y : CrossIssuer) : Nat :=
  y.held * Valuation.valuationPrice d u y.mark y.markPrev (y.b : Int)

/-- **One issuer.** The AGs holding `Y` count at most `K / D` of `Y`'s NAV: `D · value ≤ K · nav`. -/
theorem crossIssuer_value_le (d u α τ : Nat) (y : CrossIssuer) (h : y.Ok α τ) :
    (10000 - τ) * 10000 * y.value d u ≤ α * (10000 + u) * y.nav := by
  obtain ⟨hh, ht, hb⟩ := h
  let v := Valuation.valuationPrice d u y.mark y.markPrev (y.b : Int)
  have hv : v * 10000 ≤ y.b * (10000 + u) := by
    have := valuationPrice_le_markup d u y.mark y.markPrev (y.b : Int)
    simp only [Int.toNat_natCast, Valuation.markupCap] at this
    exact (Nat.le_div_iff_mul_le (by decide)).mp this
  have hheld : (10000 - τ) * (y.held * 10000) ≤ 10000 * y.out * α :=
    calc (10000 - τ) * (y.held * 10000) ≤ (10000 - τ) * (y.issued * α) := Nat.mul_le_mul_left _ hh
      _ = ((10000 - τ) * y.issued) * α := by rw [Nat.mul_assoc]
      _ ≤ 10000 * y.out * α := Nat.mul_le_mul_right _ ht
  apply Nat.le_of_mul_le_mul_left (c := 10000) _ (by decide)
  calc 10000 * ((10000 - τ) * 10000 * y.value d u)
      = ((10000 - τ) * (y.held * 10000)) * (v * 10000) := by
        simp only [CrossIssuer.value, v]; ac_rfl
    _ ≤ (10000 * y.out * α) * (y.b * (10000 + u)) := Nat.mul_le_mul hheld hv
    _ = 10000 * (α * (10000 + u)) * (y.b * y.out) := by ac_rfl
    _ ≤ 10000 * (α * (10000 + u)) * y.nav := Nat.mul_le_mul_left _ hb
    _ = 10000 * (α * (10000 + u) * y.nav) := by rw [Nat.mul_assoc]

/-- **All issuers.** Summed over the AGs, cross-holdings pass on at most `K / D` of the AGs' total
NAV, however the holdings are arranged (several AGs holding each other, cycles of any length). -/
theorem crossIssuer_total_le (d u α τ : Nat) :
    ∀ ys : List CrossIssuer, (∀ y ∈ ys, y.Ok α τ) →
      (10000 - τ) * 10000 * (ys.map (·.value d u)).sum ≤ α * (10000 + u) * (ys.map (·.nav)).sum
  | [], _ => by simp
  | y :: ys, h => by
    simp only [List.map_cons, List.sum_cons]
    rw [Nat.mul_add ((10000 - τ) * 10000), Nat.mul_add (α * (10000 + u))]
    exact Nat.add_le_add (crossIssuer_value_le d u α τ y (h y (List.mem_cons_self ..)))
      (crossIssuer_total_le d u α τ ys fun z hz => h z (List.mem_cons_of_mem _ hz))

/-- A sequence with `D · x (n + 1) ≤ D · c + K · x n` and `K ≤ D` stays bounded:
`(D − K) · x n ≤ max ((D − K) · x 0, D · c)`, so with `K < D`, `x n ≤ max (x 0, D · c / (D − K))`. -/
theorem bounded_of_step (D K c : Nat) (x : Nat → Nat) (hK : K ≤ D)
    (hstep : ∀ n, D * x (n + 1) ≤ D * c + K * x n) :
    ∀ n, (D - K) * x n ≤ max ((D - K) * x 0) (D * c)
  | 0 => Nat.le_max_left _ _
  | n + 1 => by
    have ih := bounded_of_step D K c x hK hstep n
    generalize hB : max ((D - K) * x 0) (D * c) = B at ih ⊢
    have hc : D * c ≤ B := hB ▸ Nat.le_max_right _ _
    rcases Nat.eq_zero_or_pos D with hD | hD
    · subst hD; simp
    apply Nat.le_of_mul_le_mul_left (c := D) _ hD
    calc D * ((D - K) * x (n + 1)) = (D - K) * (D * x (n + 1)) := Nat.mul_left_comm _ _ _
      _ ≤ (D - K) * (D * c + K * x n) := Nat.mul_le_mul_left _ (hstep n)
      _ = (D - K) * (D * c) + K * ((D - K) * x n) := by rw [Nat.mul_add, Nat.mul_left_comm K]
      _ ≤ (D - K) * B + K * B := Nat.add_le_add (Nat.mul_le_mul_left _ hc) (Nat.mul_le_mul_left _ ih)
      _ = D * B := by rw [← Nat.add_mul, Nat.sub_add_cancel hK]

/-- **Book values stay bounded.** Let `total n` be the AGs' total NAV at valuation point `n`, the
sum of the NAVs of the issuers `issuers n`, and let the next total be at most `c` (the AGs' cash
and bonds, which valuation does not change) plus what the cross-holdings pass on. If the limits
hold at every point and `maxCrossHoldingBps · (10 000 + maxMarkupBps) < (10 000 − maxTreasuryBps) ·
10 000` (`WorldConfig.validate`), the total NAV never exceeds
`max (total 0, D · c / (D − K))`, at every valuation point and whatever the marks are; each AG's
NAV is part of it and its BVPS at most its NAV over its outstanding shares. With the stake limit
alone (rules version 3), `K` could reach `D` and more (design §3.12, the ring of nine AGs).

`hstep` with a constant `c` is an assumption: it holds while no new money comes in. Bond interest,
trades with the house funds and the cash in lieu of a liquidation add money, which raises `c` and
with it the bound; none of them depends on the cross-holdings. -/
theorem crossHoldings_bounded (d u α τ c : Nat) (hK : α * (10000 + u) < (10000 - τ) * 10000)
    (total : Nat → Nat) (issuers : Nat → List CrossIssuer)
    (hok : ∀ n, ∀ y ∈ issuers n, y.Ok α τ)
    (hnav : ∀ n, ((issuers n).map (·.nav)).sum = total n)
    (hstep : ∀ n, total (n + 1) ≤ c + ((issuers n).map (·.value d u)).sum) :
    ∀ n, ((10000 - τ) * 10000 - α * (10000 + u)) * total n ≤
      max (((10000 - τ) * 10000 - α * (10000 + u)) * total 0) ((10000 - τ) * 10000 * c) := by
  apply bounded_of_step _ _ c total (Nat.le_of_lt hK)
  intro n
  have h := crossIssuer_total_le d u α τ (issuers n) (hok n)
  rw [hnav n] at h
  calc (10000 - τ) * 10000 * total (n + 1)
      ≤ (10000 - τ) * 10000 * (c + ((issuers n).map (·.value d u)).sum) :=
        Nat.mul_le_mul_left _ (hstep n)
    _ = (10000 - τ) * 10000 * c + (10000 - τ) * 10000 * ((issuers n).map (·.value d u)).sum :=
        Nat.mul_add _ _ _
    _ ≤ (10000 - τ) * 10000 * c + α * (10000 + u) * total n := Nat.add_le_add_left h _

/-- The defaults satisfy the condition: `5 000 · 11 000 < 9 000 · 10 000`, a factor of 0.61 per
valuation point. -/
example : ({} : RulesConfig).maxCrossHoldingBps * (10000 + ({} : RulesConfig).maxMarkupBps) <
    (10000 - ({} : RulesConfig).maxTreasuryBps) * 10000 := by decide

end Agora.Proofs
