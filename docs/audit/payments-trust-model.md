# Payments Trust Model Audit & Risk Assessment

## 1. Client Authorization & Service Role Inventory

| Component | Operation | Table / Endpoint | Client Used | Authentication Context | Risk / Assessment |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `pawapay-deposit` | SELECT | `rides` | `service_role` | Edge Function secret | Reads `depart_at` to compute refund eligibility. |
| `pawapay-deposit` | SELECT / DELETE / INSERT | `payments` | `service_role` | Edge Function secret | Clears existing failed payment and inserts new row (`escrow_status: 'holding'`, `deposit_status: 'pending'`). |
| `pawapay-deposit` | UPDATE (via `syncDepositStatus`) | `payments`, `bookings` | `service_role` | Edge Function secret | Updates payment status and confirms booking on payment completion. |
| `pawapay-payout` | SELECT | `payments` | `service_role` | Edge Function secret | Reads payment row (`net_amount`, `deposit_status`, `escrow_status`). |
| `pawapay-payout` | UPDATE | `payments` | `service_role` | Edge Function secret | Writes `payout_id`, `payout_status`, `driver_phone`. |
| `pawapay-payout` | UPDATE (via `syncPayoutStatus`) | `payments` | `service_role` | Edge Function secret | Updates `escrow_status: 'released'`, `released_at: now()`. |
| `pawapay-check-status` | SELECT / UPDATE | `payments` | `service_role` | Edge Function secret | Polls PawaPay and updates deposit status. |
| `pawapay-check-payout-status` | SELECT / UPDATE | `payments` | `service_role` | Edge Function secret | Polls PawaPay and updates payout status. |
| `pawapay-webhook` | SELECT / UPDATE | `payments`, `bookings` | `service_role` | Edge Function secret | Reconciles deposit/payout/refund callbacks from PawaPay. |
| `lib/payments.ts` (`getPaymentForBooking`) | SELECT | `payments` | **User JWT** | Authenticated user | Queries booking payment row. |
| `lib/payments.ts` (`getPaymentById`) | SELECT | `payments` | **User JWT** | Authenticated user | Queries payment by ID. |
| `lib/payments.ts` (`verifyGpsAndPayout:267`) | **UPDATE** | `payments` | **User JWT** | Authenticated user | Directly updates `driver_end_lat`, `driver_end_lng`, `distance_km`. |
| `lib/payments.ts` (`verifyGpsAndPayout:277`) | **UPDATE** | `payments` | **User JWT** | Authenticated user | Directly updates `gps_verified: true`. |
| `lib/payments.ts` (`verifyGpsAndPayout:302`) | **UPDATE** | `payments` | **User JWT** | Authenticated user | Directly updates `escrow_status: 'disputed'`. |
| `rides/[id].tsx:314` | **UPDATE** | `payments` | **User JWT** | Authenticated user | Directly updates `escrow_status: 'disputed'`. |
| `lib/bookings.ts:47` | **INSERT** | `bookings` | **User JWT** | Authenticated user | Inserts new booking row. |
| `lib/bookings.ts:123,133,242,333,419` | **UPDATE** | `bookings` | **User JWT** | Authenticated user | Updates `status`, `seats` directly from client. |

---

## 2. Live RLS Permissions & Writable Columns

### A. `public.payments` Table
Under the live database policies:
- **INSERT Policy (`Authenticated users can insert payments`)**:
  - `WITH CHECK ((auth.uid() = passenger_id))`
  - **Writable Columns**: Every column in `public.payments` can be set on insert:
    `id`, `booking_id`, `ride_id`, `passenger_id`, `driver_id`, `deposit_id`, `payout_id`, `gross_amount`, `service_fee`, `net_amount`, `currency`, `passenger_phone`, `driver_phone`, `network`, `escrow_status`, `deposit_status`, `payout_status`, `gps_verified`, `driver_end_lat`, `driver_end_lng`, `distance_km`, `refund_eligible_at`, `released_at`, `created_at`.
  - **Vulnerability**: While `passenger_id` must match `auth.uid()`, **`driver_id` is unrestricted** (the user can set `driver_id = auth.uid()`). Furthermore, `deposit_status` can be set to `'completed'`, `escrow_status` to `'holding'`, and `net_amount` to any arbitrary positive integer.

- **UPDATE Policy (`Users can update their own payments`)**:
  - `USING (((auth.uid() = passenger_id) OR (auth.uid() = driver_id)))`
  - `WITH CHECK (none)`
  - **Writable Columns**: All columns can be modified by passenger or driver without column restriction, including `escrow_status`, `deposit_status`, `payout_status`, `net_amount`, `gross_amount`, `payout_id`, `driver_phone`, and `gps_verified`.

### B. `public.bookings` Table
- **UPDATE Policy (`Users can update their own bookings or bookings on their rides`)**:
  - `USING (((auth.uid() = passenger_id) OR (EXISTS (SELECT 1 FROM rides r WHERE r.id = bookings.ride_id AND r.posted_by = auth.uid()))))`
  - `WITH CHECK (none)`
  - **Writable Columns**: All columns can be updated directly by client: `status`, `seats`, `passenger_id`, `ride_id`, `created_at`, `updated_at`.

---

## 3. `pawapay-payout` Vulnerability Walkthrough

### Question Analysis:
Before disbursing money, does `pawapay-payout`:
1. **Re-verify deposit with PawaPay?** **NO.** In `supabase/functions/pawapay-payout/index.ts:107`:
   ```typescript
   if (payment.deposit_status !== "completed") {
     // Re-verify deposit with PawaPay API...
   }
   ```
   If the database row already has `deposit_status = 'completed'`, the re-verification block (lines 108–138) is **completely bypassed**.
2. **Check booking or ride state?** **NO.** Neither `bookings` nor `rides` is queried in `pawapay-payout`.
3. **Compute the amount server-side?** **NO.** In `pawapay-payout/index.ts:177`:
   ```typescript
   const amount = formatPayoutAmount(netAmount ?? payment.net_amount ?? 0);
   ```
   It accepts `netAmount` from the untrusted request payload (`req.json()`) or falls back to `payment.net_amount` stored in the client-writable row.

### Exploit Walkthrough (Step-by-Step):

1. **Attacker Authentication**:
   The attacker authenticates as a standard user with `auth.uid() = Attacker_ID`.
2. **Direct Row Forgery**:
   The attacker issues a direct `supabase.from('payments').insert(...)` call using their user JWT:
   ```typescript
   await supabase.from('payments').insert({
     passenger_id: Attacker_ID,       // Satisfies RLS: auth.uid() = passenger_id
     driver_id: Attacker_ID,          // Sets themself as the recipient driver
     booking_id: crypto.randomUUID(), // Arbitrary UUID
     ride_id: crypto.randomUUID(),    // Arbitrary UUID
     gross_amount: 100000,
     net_amount: 100000,              // RWF 100,000 desired payout
     currency: 'RWF',
     deposit_status: 'completed',     // Bypasses deposit verification check!
     escrow_status: 'holding',
     driver_phone: '+250788111222',   // Attacker's real MTN MoMo number
   });
   ```
   *Outcome:* **Succeeds.** RLS policy passes because `passenger_id == auth.uid()`.
3. **Trigger Payout Function**:
   The attacker invokes `pawapay-payout`:
   ```typescript
   await supabase.functions.invoke('pawapay-payout', {
     body: {
       paymentId: forgedPaymentId,
       driverPhone: '+250788111222',
       netAmount: 100000,
     },
   });
   ```
   *Execution inside `pawapay-payout/index.ts`:*
   - Line 77: Edge Function uses `service_role` to fetch payment row.
   - Line 81–84: Record found.
   - Line 89: `payment.payout_id` is null (proceeds).
   - Line 107: `payment.deposit_status` is `'completed'`. Lines 108–138 are **skipped**. PawaPay is never queried for deposit confirmation.
   - Line 140–144: Phone normalized to `250788111222`.
   - Line 177: Sets payout amount to `100000`.
   - Line 191: Calls `fetch("${PAWAPAY_URL}/v2/payouts", ...)` using WeShare's production API token.
4. **Disbursement**:
   PawaPay dispatches RWF 100,000 from WeShare's corporate balance to the attacker's mobile phone.
   *Total attacker cost: RWF 0.*

---

## 4. Minimal Proposed Fix (Non-Disruptive Architecture)

### 1. Database RLS Lockdown on `public.payments`
- **Revoke `INSERT`, `UPDATE`, `DELETE`** from `anon`, `authenticated`, and `public`.
- **Grant `SELECT` only** to `authenticated`:
  ```sql
  create policy "Users can view own payments"
    on public.payments for select
    using (auth.uid() = passenger_id or auth.uid() = driver_id);
  ```
- All inserts and updates must be executed via `service_role` inside Supabase Edge Functions.

### 2. Move GPS Destination & Dispute Logic to Edge Function
- Create Edge Function `verify-ride-completion`:
  1. Authenticates caller's JWT (`auth.uid()`).
  2. Asserts caller is the driver (`rides.posted_by = auth.uid()`).
  3. Computes distance between destination (`rides.to_lat`, `rides.to_lng`) and driver coordinates server-side.
  4. If distance > 5.0 km: Updates `payments.escrow_status = 'disputed'`, `payments.distance_km = distance` via `service_role`.
  5. If distance <= 5.0 km: Marks `payments.gps_verified = true` and triggers payout routine.

### 3. Server-Side Payout Validation in `pawapay-payout`
- **Never trust client `netAmount` or unverified `payment.net_amount`**:
  Compute amount strictly server-side:
  `netAmount = ride.price_rwf * booking.seats * 0.95`.
- **Always verify deposit with PawaPay API**:
  Even if `payment.deposit_status == 'completed'`, verify that `payment.deposit_id` exists in PawaPay's ledger and returned `COMPLETED`.
- **Verify Booking and Ride State**:
  Require `rides.status = 'completed'` and `bookings.status = 'confirmed'`.
