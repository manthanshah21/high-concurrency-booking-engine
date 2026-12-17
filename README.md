# High-Concurrency Movie Ticket Booking Schema

This submission models theatre showtimes for the next seven dates and the booking path for individual seats. The executable DDL, sample rows, and P2 query are in [`booking_schema.sql`](booking_schema.sql). It targets MySQL 8.0.16+ with InnoDB.

## Entities and tables

All primary keys are surrogate `BIGINT UNSIGNED` identifiers unless noted. `booking_schema.sql` is the authoritative source for exact types, keys, checks, and foreign keys.

| Table | Attributes | Purpose and key constraints |
|---|---|---|
| `theatres` | `theatre_id`, `name`, `timezone`, `address_line`, `city`, `created_at` | Theatre identity and local timezone. |
| `screens` | `screen_id`, `theatre_id`, `screen_name`, `created_at` | A screen belongs to one theatre; screen name is unique within that theatre. |
| `seats` | `seat_id`, `screen_id`, `row_label`, `seat_number`, `seat_type` | Physical seat map. Position is unique within its screen. |
| `movies` | `movie_id`, `title`, `language`, `duration_minutes`, `certification` | Movie catalogue data. |
| `customers` | `customer_id`, `email`, `full_name`, `created_at` | Booking customer identity; email is unique. |
| `shows` | `show_id`, `screen_id`, `movie_id`, `starts_at`, `ends_at`, `booking_status`, `created_at` | A movie on a screen at a time. One show per screen start time; time range is indexed for date lookup. Times are theatre-local `DATETIME`; application converts date boundaries using theatre timezone. |
| `show_seats` | `show_id`, `screen_id`, `seat_id`, `seat_status`, `hold_token`, `hold_expires_at`, `booking_id`, `price`, `updated_at` | Inventory for each seat at each show. Composite primary key `(show_id, seat_id)` is the unique concurrency row for a seat. Composite foreign keys ensure the seat belongs to the show's screen. A state check requires available seats to have no owner, held seats to have a booking and live hold token/expiry, and booked seats to retain their booking owner. |
| `bookings` | `booking_id`, `customer_id`, `show_id`, `hold_token`, `booking_status`, `total_amount`, `currency`, `hold_expires_at`, `created_at`, `updated_at` | A customer checkout/hold for one show. Hold token is unique; expiry and customer history are indexed. |
| `booking_seats` | `booking_id`, `show_id`, `seat_id`, `unit_price` | Booking line items with price snapshot. Composite primary key prevents duplicate seat lines within a booking. Historical bookings can refer to the same show seat over time after expiration/cancellation. |
| `payments` | `payment_id`, `booking_id`, `provider`, `provider_payment_id`, `payment_status`, `amount`, `currency`, `created_at`, `updated_at` | Payment state and provider reference. Provider payment ID is unique per provider. |
| `payment_webhook_events` | `webhook_event_id`, `provider`, `provider_event_id`, `payment_id`, `event_type`, `payload`, `processing_status`, `received_at`, `processed_at` | Durable webhook inbox. Unique `(provider, provider_event_id)` makes event ingestion idempotent. |

The sample data inserts one theatre, one screen, three seats, one movie, one customer, one show, and inventory rows for that show. It is intentionally small and runnable as-is.

## Normalization

- **1NF:** Columns hold single values; repeating seats are represented by `booking_seats` and `show_seats` rows rather than arrays or comma-separated values.
- **2NF:** Non-key attributes in the composite-key tables depend on the full key. For example, availability and price in `show_seats` depend on both `show_id` and `seat_id`.
- **3NF:** Theatre, screen, seat, movie, and show facts are stored once in their respective tables. A show stores screen and movie IDs, not repeated theatre, screen, and movie descriptions. Booking line prices are deliberate historical snapshots, not duplicated catalogue facts.
- **BCNF:** Every determinant represented by a candidate key is a key: theatre/screen name, screen/seat position, screen/show start, show/seat inventory, provider/payment reference, provider/webhook event reference, and the declared primary keys. The schema avoids storing derived date, show count, or seat count values.

## High-concurrency hold and booking strategy

MySQL `show_seats` rows are the authoritative source of truth. Redis may coordinate timers and absorb burst work, but a Redis key alone must never authorize a booking. Use a cryptographically random 16-byte `hold_token`, shared by the booking and its claimed inventory rows.

The `chk_show_seats_state` constraint enforces the inventory state tuple at the database boundary: `AVAILABLE` has no booking or hold metadata, `HELD` has all three owner/hold values, and `BOOKED` keeps its booking ID while hold metadata is cleared. This prevents application bugs from persisting a hold that has no owner or an available seat that still appears owned.

1. Start an InnoDB transaction. Create the pending booking with an expiry timestamp, then claim every requested seat using conditional updates in stable `(show_id, seat_id)` order. A claim only succeeds for `AVAILABLE` rows or expired `HELD` rows. Set `seat_status='HELD'`, token, expiry, and `booking_id` together. Verify the affected-row count equals the requested seat count; otherwise roll back the entire transaction. The conditional update is atomic and serializes contenders on each inventory row. A retry after an uncertain client timeout should reuse the same request/hold idempotency key so it can return the original hold instead of creating a second one.
2. Insert `booking_seats`, commit, then enqueue a Redis delayed job with the booking ID and hold token. Queue delivery is at least once; duplicate expiry jobs are harmless. Keep a database expiry sweeper as recovery if Redis loses a job. The sweeper must also transition the old booking from `PENDING_PAYMENT` to `EXPIRED`, even if its seat was already reclaimed by another hold.
3. On payment success, start a transaction, lock the booking row and all its show-seat rows (`SELECT ... FOR UPDATE` in stable order), and verify status, token, expiry, seat ownership, and payment amount/currency. Change the booking to `CONFIRMED`, inventory rows to `BOOKED` (clear hold fields, retain `booking_id`), and payment state to `CAPTURED` in the same transaction. If payment succeeds after the hold expires, do not take seats back from a new holder; mark/record the late payment and begin a refund/compensation path.
4. On expiry, lock the booking and seats and release only rows whose `booking_id` and `hold_token` still match and whose booking remains pending and expired. Set those rows to `AVAILABLE` and clear `hold_token`, `hold_expires_at`, and `booking_id`. Mark the old booking expired in the same transaction. A stale timer cannot free a seat claimed by a newer hold because the token/booking predicate will no longer match.
5. Insert each payment webhook into `payment_webhook_events` with `INSERT ... ON DUPLICATE KEY` keyed by provider event ID. Process the event and update payment/booking in a transaction. Re-deliveries find the unique event and do not apply the state transition twice. A transactional outbox can be added when publishing downstream messages so database changes and queue events cannot diverge. Verify webhook signatures before recording trusted state changes; acknowledge only after the durable inbox insert succeeds.
6. A payment failure marks the payment failed and releases seats only if that booking still owns the matching held rows. A payment success that races expiry must lock and inspect the same booking/seat rows as the expiry worker. Exactly one transaction wins; if expiry/reallocation wins, late success follows a refund/compensation path.

For a multi-seat claim, execute this conditional statement once per seat in a single transaction (bind parameters and check each row count):

```sql
UPDATE show_seats
SET seat_status = 'HELD',
    hold_token = UNHEX(:hold_token_hex),
    hold_expires_at = :expires_at,
    booking_id = :booking_id
WHERE show_id = :show_id
  AND seat_id = :seat_id
  AND (seat_status = 'AVAILABLE'
       OR (seat_status = 'HELD' AND hold_expires_at <= CURRENT_TIMESTAMP(6)));
```

This optimistic conditional update works well for short claims and lets competing users fail fast. `SELECT ... FOR UPDATE` is appropriate for multi-row state transitions such as confirming or expiring a booking. Always lock seats in the same order to reduce deadlocks; retry MySQL deadlock victims with bounded backoff. A failed claim, timeout, or deadlock must not leave a partial multi-seat hold because all claimed rows roll back together.

## P2: list shows for a theatre and date

The query in `booking_schema.sql` filters the theatre and uses a half-open timestamp range (`>= start of date`, `< start of next date`) so it can use the `(screen_id, starts_at, booking_status)` index without applying `DATE()` to the indexed column. It returns one row per show with movie name, screen, start/end timestamps, and display-formatted time. For an API, bind the theatre ID and the two local midnight boundaries derived using that theatre's timezone; this handles daylight-saving transitions correctly where relevant.

The next-seven-date picker can derive seven dates in the application and query shows for the selected date. If the UI needs days with no shows too, return the date list separately; this query intentionally returns only scheduled shows.

## Scenario checklist and load test plan

| Scenario | Expected result |
|---|---|
| Two requests claim the same available seat concurrently | Exactly one conditional update succeeds; the losing transaction rolls back all seats in its multi-seat request. |
| Two requests overlap on one seat in a multi-seat selection | The all-or-nothing transaction leaves no partial hold for the loser. |
| A hold expires | The token-matched expiry worker releases its seats and marks the booking expired. |
| An old expiry job runs after a seat was re-held | Token and booking ID mismatch; the new hold remains intact. |
| Payment succeeds before expiry | Booking, seats, and payment become confirmed/booked/captured atomically. |
| Payment succeeds after a seat has been reallocated | The new booking remains untouched; the late payment is refunded or compensated. |
| The same webhook is delivered repeatedly | Unique provider/event ID and transactional processing apply its state transition once. |
| Payment failure races with successful payment | Row locks plus legal state transitions ensure one terminal outcome; duplicate/late events do not regress confirmed state. |
| Show query for a theatre/date | Only scheduled shows in the selected theatre-local half-open date range are returned in start-time order. |

For a load test, seed one show with a known seat inventory and launch many clients behind a barrier, all requesting the same seat (then repeat with overlapping multi-seat selections). Record successes, failed claims, latency percentiles, database deadlocks/retries, and queue lag. Assert that at most one active hold or confirmed booking owns each `(show_id, seat_id)`, every successful multi-seat request owns all selected seats, expired holds become available within the expiry SLO, and replaying each payment event does not change final state after its first application. Include a mixed workload across many shows to measure throughput without a single hot-seat bottleneck. The brief does not provide a running API or load-test harness, so these are acceptance scenarios rather than measured benchmark results.
