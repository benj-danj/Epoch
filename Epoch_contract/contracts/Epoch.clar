;; Epoch - Time-locked Bitcoin Liquidity Pool
;; Programmable release schedules for vesting, escrow, and staged settlements
;; Built for the Stacks blockchain using Clarity 2+

;; ============================================================
;; CONSTANTS
;; ============================================================

(define-constant CONTRACT-OWNER tx-sender)

;; Error codes
(define-constant ERR-NOT-AUTHORIZED        (err u100))
(define-constant ERR-POOL-NOT-FOUND        (err u101))
(define-constant ERR-SCHEDULE-NOT-FOUND    (err u102))
(define-constant ERR-ALREADY-EXISTS        (err u103))
(define-constant ERR-INVALID-AMOUNT        (err u104))
(define-constant ERR-INVALID-PARAMS        (err u105))
(define-constant ERR-LOCKED                (err u106))
(define-constant ERR-NOTHING-TO-CLAIM      (err u107))
(define-constant ERR-POOL-INACTIVE         (err u108))
(define-constant ERR-BENEFICIARY-NOT-FOUND (err u109))
(define-constant ERR-ESCROW-NOT-FOUND      (err u110))
(define-constant ERR-ESCROW-ALREADY-CLOSED (err u111))
(define-constant ERR-ESCROW-NOT-EXPIRED    (err u112))
(define-constant ERR-TRANSFER-FAILED       (err u113))
(define-constant ERR-OVERFLOW              (err u114))
(define-constant ERR-ZERO-STAGES           (err u115))
(define-constant ERR-MAX-STAGES-EXCEEDED   (err u116))
(define-constant ERR-STAGE-NOT-FOUND       (err u117))
(define-constant ERR-STAGE-ALREADY-CLAIMED (err u118))
(define-constant ERR-CLIFF-NOT-REACHED     (err u119))
(define-constant ERR-PAUSED                (err u120))
(define-constant ERR-DEPOSIT-LIMIT         (err u121))

;; Pool types
(define-constant POOL-TYPE-VESTING  u1)
(define-constant POOL-TYPE-ESCROW   u2)
(define-constant POOL-TYPE-STAGED   u3)

;; Escrow states
(define-constant ESCROW-STATE-ACTIVE    u1)
(define-constant ESCROW-STATE-RELEASED  u2)
(define-constant ESCROW-STATE-REFUNDED  u3)
(define-constant ESCROW-STATE-DISPUTED  u4)

;; Limits
(define-constant MAX-STAGES            u24)
(define-constant MAX-BENEFICIARIES     u50)
(define-constant BASIS-POINTS          u10000)
(define-constant MAX-DEPOSIT           u1000000000000) ;; 10,000 BTC in sats

;; ============================================================
;; DATA VARS
;; ============================================================

(define-data-var pool-nonce            uint u0)
(define-data-var escrow-nonce          uint u0)
(define-data-var contract-paused       bool false)
(define-data-var protocol-fee-bp       uint u50)   ;; 0.5% in basis points
(define-data-var fee-recipient         principal CONTRACT-OWNER)
(define-data-var total-fees-collected  uint u0)

;; ============================================================
;; DATA MAPS
;; ============================================================

;; --- Vesting / Staged Pool ---
;; A pool holds a total allocation and a release schedule.
(define-map pools
  { pool-id: uint }
  {
    creator:         principal,
    pool-type:       uint,
    token-contract:  (optional principal),  ;; none = STX
    total-amount:    uint,
    released-amount: uint,
    cliff-height:    uint,   ;; block height at which first release is unlocked
    start-height:    uint,   ;; vesting start block
    end-height:      uint,   ;; vesting end block
    created-at:      uint,
    active:          bool,
    metadata:        (string-ascii 128)
  }
)

;; Per-beneficiary allocation within a vesting pool
(define-map pool-beneficiaries
  { pool-id: uint, beneficiary: principal }
  {
    allocated-amount:  uint,
    claimed-amount:    uint,
    last-claim-height: uint
  }
)

;; Staged settlement: discrete tranches released at specific block heights
(define-map pool-stages
  { pool-id: uint, stage-index: uint }
  {
    unlock-height: uint,
    stage-amount:  uint,
    claimed:       bool,
    claimed-at:    uint
  }
)

;; Number of stages per staged pool
(define-map pool-stage-count
  { pool-id: uint }
  { count: uint }
)

;; Number of beneficiaries per pool
(define-map pool-beneficiary-count
  { pool-id: uint }
  { count: uint }
)

;; --- Escrow ---
(define-map escrows
  { escrow-id: uint }
  {
    depositor:      principal,
    beneficiary:    principal,
    arbiter:        principal,
    token-contract: (optional principal),
    amount:         uint,
    unlock-height:  uint,   ;; after this height depositor can reclaim if not released
    state:          uint,
    created-at:     uint,
    closed-at:      uint,
    metadata:       (string-ascii 128)
  }
)

;; Track escrow count per depositor for lookup
(define-map depositor-escrow-count
  { depositor: principal }
  { count: uint }
)

;; ============================================================
;; PRIVATE HELPERS
;; ============================================================

(define-private (is-contract-owner)
  (is-eq tx-sender CONTRACT-OWNER)
)

(define-private (next-pool-id)
  (let ((id (+ (var-get pool-nonce) u1)))
    (var-set pool-nonce id)
    id
  )
)

(define-private (next-escrow-id)
  (let ((id (+ (var-get escrow-nonce) u1)))
    (var-set escrow-nonce id)
    id
  )
)

;; Calculate linearly vested amount for a beneficiary.
;; Returns vested = allocated * elapsed / duration, capped at allocated.
;; Returns u0 if cliff not yet reached.
(define-private (calc-linear-vested
    (allocated    uint)
    (start-height uint)
    (end-height   uint)
    (cliff-height uint))
  (let (
    (current-height stacks-block-height)
  )
    (if (< current-height cliff-height)
      u0  ;; cliff not reached yet
      (if (>= current-height end-height)
        allocated  ;; fully vested
        (let (
          (elapsed  (- current-height start-height))
          (duration (- end-height start-height))
        )
          (/ (* allocated elapsed) duration)
        )
      )
    )
  )
)

(define-private (accrue-protocol-fee (gross-amount uint))
  (let (
    (fee (/ (* gross-amount (var-get protocol-fee-bp)) BASIS-POINTS))
  )
    (var-set total-fees-collected (+ (var-get total-fees-collected) fee))
    fee
  )
)

;; ============================================================
;; ADMIN FUNCTIONS
;; ============================================================

;; Pause or unpause all user-facing state-changing operations.
(define-public (set-paused (paused bool))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (var-set contract-paused paused)
    (ok paused)
  )
)

;; Update the protocol fee (max 5% = 500 basis points).
(define-public (set-protocol-fee (fee-bp uint))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (asserts! (<= fee-bp u500) ERR-INVALID-PARAMS)
    (var-set protocol-fee-bp fee-bp)
    (ok fee-bp)
  )
)

;; Update the address that receives collected protocol fees.
(define-public (set-fee-recipient (recipient principal))
  (begin
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (var-set fee-recipient recipient)
    (ok recipient)
  )
)

;; Withdraw accumulated protocol fees to the designated recipient.
(define-public (collect-fees)
  (let (
    (fees (var-get total-fees-collected))
  )
    (asserts! (is-contract-owner) ERR-NOT-AUTHORIZED)
    (asserts! (> fees u0) ERR-NOTHING-TO-CLAIM)
    (var-set total-fees-collected u0)
    (try! (as-contract (stx-transfer? fees tx-sender (var-get fee-recipient))))
    (ok fees)
  )
)

;; ============================================================
;; VESTING POOL - CREATE & MANAGE
;; ============================================================

;; Create a linear vesting pool funded with STX.
;; The caller deposits `total-amount` STX up-front. Beneficiaries
;; are added afterwards via add-vesting-beneficiary.
(define-public (create-vesting-pool
    (total-amount  uint)
    (cliff-height  uint)
    (start-height  uint)
    (end-height    uint)
    (metadata      (string-ascii 128)))
  (let (
    (pool-id    (next-pool-id))
    (fee        (accrue-protocol-fee total-amount))
    (net-amount (- total-amount fee))
    (current-h  stacks-block-height)
  )
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (> total-amount u0)             ERR-INVALID-AMOUNT)
    (asserts! (<= total-amount MAX-DEPOSIT)   ERR-DEPOSIT-LIMIT)
    (asserts! (>= cliff-height start-height)  ERR-INVALID-PARAMS)
    (asserts! (> end-height cliff-height)     ERR-INVALID-PARAMS)
    (asserts! (>= start-height current-h)     ERR-INVALID-PARAMS)

    ;; Transfer gross amount into contract escrow
    (try! (stx-transfer? total-amount tx-sender (as-contract tx-sender)))

    (map-set pools
      { pool-id: pool-id }
      {
        creator:         tx-sender,
        pool-type:       POOL-TYPE-VESTING,
        token-contract:  none,
        total-amount:    net-amount,
        released-amount: u0,
        cliff-height:    cliff-height,
        start-height:    start-height,
        end-height:      end-height,
        created-at:      current-h,
        active:          true,
        metadata:        metadata
      }
    )
    (map-set pool-beneficiary-count { pool-id: pool-id } { count: u0 })

    (print {
      event:        "vesting-pool-created",
      pool-id:      pool-id,
      creator:      tx-sender,
      total-amount: net-amount,
      start-height: start-height,
      end-height:   end-height,
      cliff-height: cliff-height
    })
    (ok pool-id)
  )
)

;; Add a beneficiary to a vesting pool with a specific allocation.
;; Only callable by the pool creator. Allocations are reserved from the pool balance.
(define-public (add-vesting-beneficiary
    (pool-id   uint)
    (who       principal)
    (allocated uint))
  (let (
    (pool (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND))
    (bc   (default-to { count: u0 }
            (map-get? pool-beneficiary-count { pool-id: pool-id })))
  )
    (asserts! (not (var-get contract-paused))              ERR-PAUSED)
    (asserts! (is-eq (get creator pool) tx-sender)         ERR-NOT-AUTHORIZED)
    (asserts! (get active pool)                            ERR-POOL-INACTIVE)
    (asserts! (is-eq (get pool-type pool) POOL-TYPE-VESTING) ERR-INVALID-PARAMS)
    (asserts! (> allocated u0)                             ERR-INVALID-AMOUNT)
    (asserts! (< (get count bc) MAX-BENEFICIARIES)         ERR-INVALID-PARAMS)
    (asserts! (is-none
      (map-get? pool-beneficiaries { pool-id: pool-id, beneficiary: who }))
      ERR-ALREADY-EXISTS)

    ;; Ensure cumulative allocations stay within net pool amount
    (asserts! (<= (+ (get released-amount pool) allocated)
                  (get total-amount pool))
              ERR-INVALID-AMOUNT)

    (map-set pool-beneficiaries
      { pool-id: pool-id, beneficiary: who }
      {
        allocated-amount:  allocated,
        claimed-amount:    u0,
        last-claim-height: u0
      }
    )
    (map-set pool-beneficiary-count
      { pool-id: pool-id }
      { count: (+ (get count bc) u1) }
    )
    ;; released-amount tracks committed allocations here (not yet transferred out)
    (map-set pools
      { pool-id: pool-id }
      (merge pool { released-amount: (+ (get released-amount pool) allocated) })
    )

    (print {
      event:     "beneficiary-added",
      pool-id:   pool-id,
      who:       who,
      allocated: allocated
    })
    (ok true)
  )
)

;; Beneficiary claims their currently vested (but unclaimed) STX.
;; Uses linear vesting between start-height and end-height with an optional cliff.
(define-public (claim-vested (pool-id uint))
  (let (
    (pool  (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND))
    (bdata (unwrap!
      (map-get? pool-beneficiaries { pool-id: pool-id, beneficiary: tx-sender })
      ERR-BENEFICIARY-NOT-FOUND))
    (allocated       (get allocated-amount bdata))
    (already-claimed (get claimed-amount   bdata))
    (vested          (calc-linear-vested
                       allocated
                       (get start-height pool)
                       (get end-height   pool)
                       (get cliff-height pool)))
    (claimable       (- vested already-claimed))
  )
    (asserts! (not (var-get contract-paused))              ERR-PAUSED)
    (asserts! (get active pool)                            ERR-POOL-INACTIVE)
    (asserts! (is-eq (get pool-type pool) POOL-TYPE-VESTING) ERR-INVALID-PARAMS)
    (asserts! (>= stacks-block-height (get cliff-height pool)) ERR-CLIFF-NOT-REACHED)
    (asserts! (> claimable u0)                             ERR-NOTHING-TO-CLAIM)

    (map-set pool-beneficiaries
      { pool-id: pool-id, beneficiary: tx-sender }
      (merge bdata {
        claimed-amount:    (+ already-claimed claimable),
        last-claim-height: stacks-block-height
      })
    )

    (try! (as-contract
      (stx-transfer? claimable (as-contract tx-sender) tx-sender)
    ))

    (print {
      event:     "vested-claimed",
      pool-id:   pool-id,
      claimer:   tx-sender,
      amount:    claimable,
      at-height: stacks-block-height
    })
    (ok claimable)
  )
)

;; ============================================================
;; STAGED SETTLEMENT POOL - CREATE & CLAIM
;; ============================================================

;; Create a staged settlement pool funded up-front.
;; A single beneficiary claims discrete tranches (stages) added by the creator.
(define-public (create-staged-pool
    (beneficiary   principal)
    (total-amount  uint)
    (metadata      (string-ascii 128)))
  (let (
    (pool-id    (next-pool-id))
    (fee        (accrue-protocol-fee total-amount))
    (net-amount (- total-amount fee))
    (current-h  stacks-block-height)
  )
    (asserts! (not (var-get contract-paused)) ERR-PAUSED)
    (asserts! (> total-amount u0)             ERR-INVALID-AMOUNT)
    (asserts! (<= total-amount MAX-DEPOSIT)   ERR-DEPOSIT-LIMIT)

    (try! (stx-transfer? total-amount tx-sender (as-contract tx-sender)))

    (map-set pools
      { pool-id: pool-id }
      {
        creator:         tx-sender,
        pool-type:       POOL-TYPE-STAGED,
        token-contract:  none,
        total-amount:    net-amount,
        released-amount: u0,
        cliff-height:    u0,
        start-height:    current-h,
        end-height:      u0,
        created-at:      current-h,
        active:          true,
        metadata:        metadata
      }
    )
    ;; Register beneficiary with full allocation ceiling
    (map-set pool-beneficiaries
      { pool-id: pool-id, beneficiary: beneficiary }
      {
        allocated-amount:  net-amount,
        claimed-amount:    u0,
        last-claim-height: u0
      }
    )
    (map-set pool-stage-count { pool-id: pool-id } { count: u0 })

    (print {
      event:        "staged-pool-created",
      pool-id:      pool-id,
      creator:      tx-sender,
      beneficiary:  beneficiary,
      total-amount: net-amount
    })
    (ok pool-id)
  )
)

;; Add a tranche (stage) to a staged pool.
;; Stages are appended sequentially; each has its own unlock block and amount.
(define-public (add-stage
    (pool-id       uint)
    (unlock-height uint)
    (stage-amount  uint))
  (let (
    (pool        (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND))
    (sc          (default-to { count: u0 }
                   (map-get? pool-stage-count { pool-id: pool-id })))
    (stage-index (get count sc))
  )
    (asserts! (not (var-get contract-paused))             ERR-PAUSED)
    (asserts! (is-eq (get creator pool) tx-sender)        ERR-NOT-AUTHORIZED)
    (asserts! (get active pool)                           ERR-POOL-INACTIVE)
    (asserts! (is-eq (get pool-type pool) POOL-TYPE-STAGED) ERR-INVALID-PARAMS)
    (asserts! (< stage-index MAX-STAGES)                  ERR-MAX-STAGES-EXCEEDED)
    (asserts! (> stage-amount u0)                         ERR-INVALID-AMOUNT)
    (asserts! (> unlock-height stacks-block-height)       ERR-INVALID-PARAMS)

    ;; Ensure cumulative stage amounts do not exceed the net pool balance
    (asserts! (<= (+ (get released-amount pool) stage-amount)
                  (get total-amount pool))
              ERR-INVALID-AMOUNT)

    (map-set pool-stages
      { pool-id: pool-id, stage-index: stage-index }
      {
        unlock-height: unlock-height,
        stage-amount:  stage-amount,
        claimed:       false,
        claimed-at:    u0
      }
    )
    (map-set pool-stage-count { pool-id: pool-id } { count: (+ stage-index u1) })
    (map-set pools
      { pool-id: pool-id }
      (merge pool { released-amount: (+ (get released-amount pool) stage-amount) })
    )

    (print {
      event:         "stage-added",
      pool-id:       pool-id,
      stage-index:   stage-index,
      unlock-height: unlock-height,
      stage-amount:  stage-amount
    })
    (ok stage-index)
  )
)

;; Beneficiary claims a specific unlocked stage by its index.
(define-public (claim-stage (pool-id uint) (stage-index uint))
  (let (
    (pool  (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND))
    (stage (unwrap!
      (map-get? pool-stages { pool-id: pool-id, stage-index: stage-index })
      ERR-STAGE-NOT-FOUND))
    (bdata (unwrap!
      (map-get? pool-beneficiaries { pool-id: pool-id, beneficiary: tx-sender })
      ERR-BENEFICIARY-NOT-FOUND))
  )
    (asserts! (not (var-get contract-paused))              ERR-PAUSED)
    (asserts! (get active pool)                            ERR-POOL-INACTIVE)
    (asserts! (is-eq (get pool-type pool) POOL-TYPE-STAGED) ERR-INVALID-PARAMS)
    (asserts! (not (get claimed stage))                    ERR-STAGE-ALREADY-CLAIMED)
    (asserts! (>= stacks-block-height (get unlock-height stage)) ERR-LOCKED)

    (map-set pool-stages
      { pool-id: pool-id, stage-index: stage-index }
      (merge stage { claimed: true, claimed-at: stacks-block-height })
    )
    (map-set pool-beneficiaries
      { pool-id: pool-id, beneficiary: tx-sender }
      (merge bdata {
        claimed-amount:    (+ (get claimed-amount bdata) (get stage-amount stage)),
        last-claim-height: stacks-block-height
      })
    )

    (try! (as-contract
      (stx-transfer? (get stage-amount stage) (as-contract tx-sender) tx-sender)
    ))

    (print {
      event:       "stage-claimed",
      pool-id:     pool-id,
      stage-index: stage-index,
      beneficiary: tx-sender,
      amount:      (get stage-amount stage),
      at-height:   stacks-block-height
    })
    (ok (get stage-amount stage))
  )
)

;; ============================================================
;; ESCROW - CREATE, RELEASE, REFUND, DISPUTE
;; ============================================================

;; Create a time-locked escrow holding STX for a beneficiary.
;;
;; - depositor  : the party that locks funds (tx-sender)
;; - beneficiary: who receives the funds upon release
;; - arbiter    : neutral third-party that can resolve disputes
;; - unlock-height: after this block the depositor can reclaim if not released
(define-public (create-escrow
    (beneficiary   principal)
    (arbiter       principal)
    (amount        uint)
    (unlock-height uint)
    (metadata      (string-ascii 128)))
  (let (
    (escrow-id  (next-escrow-id))
    (fee        (accrue-protocol-fee amount))
    (net-amount (- amount fee))
    (current-h  stacks-block-height)
    (dc         (default-to { count: u0 }
                  (map-get? depositor-escrow-count { depositor: tx-sender })))
  )
    (asserts! (not (var-get contract-paused))       ERR-PAUSED)
    (asserts! (> amount u0)                         ERR-INVALID-AMOUNT)
    (asserts! (<= amount MAX-DEPOSIT)               ERR-DEPOSIT-LIMIT)
    (asserts! (> unlock-height current-h)           ERR-INVALID-PARAMS)
    (asserts! (not (is-eq beneficiary tx-sender))   ERR-INVALID-PARAMS)

    (try! (stx-transfer? amount tx-sender (as-contract tx-sender)))

    (map-set escrows
      { escrow-id: escrow-id }
      {
        depositor:      tx-sender,
        beneficiary:    beneficiary,
        arbiter:        arbiter,
        token-contract: none,
        amount:         net-amount,
        unlock-height:  unlock-height,
        state:          ESCROW-STATE-ACTIVE,
        created-at:     current-h,
        closed-at:      u0,
        metadata:       metadata
      }
    )
    (map-set depositor-escrow-count
      { depositor: tx-sender }
      { count: (+ (get count dc) u1) }
    )

    (print {
      event:         "escrow-created",
      escrow-id:     escrow-id,
      depositor:     tx-sender,
      beneficiary:   beneficiary,
      arbiter:       arbiter,
      amount:        net-amount,
      unlock-height: unlock-height
    })
    (ok escrow-id)
  )
)

;; Depositor confirms delivery and releases funds to the beneficiary.
;; The arbiter may also call this to resolve a dispute in the beneficiary's favor.
(define-public (release-escrow (escrow-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) ERR-ESCROW-NOT-FOUND))
  )
    (asserts! (not (var-get contract-paused))                      ERR-PAUSED)
    (asserts! (is-eq (get state escrow) ESCROW-STATE-ACTIVE)       ERR-ESCROW-ALREADY-CLOSED)
    (asserts! (or (is-eq tx-sender (get depositor escrow))
                  (is-eq tx-sender (get arbiter   escrow)))
              ERR-NOT-AUTHORIZED)

    (map-set escrows
      { escrow-id: escrow-id }
      (merge escrow {
        state:     ESCROW-STATE-RELEASED,
        closed-at: stacks-block-height
      })
    )

    (try! (as-contract
      (stx-transfer? (get amount escrow) (as-contract tx-sender) (get beneficiary escrow))
    ))

    (print {
      event:       "escrow-released",
      escrow-id:   escrow-id,
      beneficiary: (get beneficiary escrow),
      amount:      (get amount escrow),
      released-by: tx-sender
    })
    (ok true)
  )
)

;; Depositor reclaims funds after the unlock-height if the escrow was not released.
;; The arbiter may also refund (dispute resolved in depositor's favor).
(define-public (refund-escrow (escrow-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) ERR-ESCROW-NOT-FOUND))
  )
    (asserts! (not (var-get contract-paused))                ERR-PAUSED)
    (asserts! (is-eq (get state escrow) ESCROW-STATE-ACTIVE) ERR-ESCROW-ALREADY-CLOSED)
    (asserts!
      (or
        ;; Depositor can self-refund after the time-lock expires
        (and (is-eq tx-sender (get depositor escrow))
             (>= stacks-block-height (get unlock-height escrow)))
        ;; Arbiter may refund at any time during an active escrow
        (is-eq tx-sender (get arbiter escrow)))
      ERR-NOT-AUTHORIZED)

    (map-set escrows
      { escrow-id: escrow-id }
      (merge escrow {
        state:     ESCROW-STATE-REFUNDED,
        closed-at: stacks-block-height
      })
    )

    (try! (as-contract
      (stx-transfer? (get amount escrow) (as-contract tx-sender) (get depositor escrow))
    ))

    (print {
      event:       "escrow-refunded",
      escrow-id:   escrow-id,
      depositor:   (get depositor escrow),
      amount:      (get amount escrow),
      refunded-by: tx-sender
    })
    (ok true)
  )
)

;; Either party (depositor or beneficiary) can flag a dispute for arbiter review.
(define-public (dispute-escrow (escrow-id uint))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) ERR-ESCROW-NOT-FOUND))
  )
    (asserts! (not (var-get contract-paused))                ERR-PAUSED)
    (asserts! (is-eq (get state escrow) ESCROW-STATE-ACTIVE) ERR-ESCROW-ALREADY-CLOSED)
    (asserts!
      (or (is-eq tx-sender (get depositor   escrow))
          (is-eq tx-sender (get beneficiary escrow)))
      ERR-NOT-AUTHORIZED)

    (map-set escrows
      { escrow-id: escrow-id }
      (merge escrow { state: ESCROW-STATE-DISPUTED })
    )

    (print {
      event:      "escrow-disputed",
      escrow-id:  escrow-id,
      raised-by:  tx-sender
    })
    (ok true)
  )
)

;; Arbiter resolves a disputed escrow.
;; Pass release=true to send funds to beneficiary, false to refund depositor.
(define-public (resolve-dispute (escrow-id uint) (release bool))
  (let (
    (escrow (unwrap! (map-get? escrows { escrow-id: escrow-id }) ERR-ESCROW-NOT-FOUND))
  )
    (asserts! (not (var-get contract-paused))                   ERR-PAUSED)
    (asserts! (is-eq tx-sender (get arbiter escrow))            ERR-NOT-AUTHORIZED)
    (asserts! (is-eq (get state escrow) ESCROW-STATE-DISPUTED)  ERR-ESCROW-ALREADY-CLOSED)

    (map-set escrows
      { escrow-id: escrow-id }
      (merge escrow {
        state:     (if release ESCROW-STATE-RELEASED ESCROW-STATE-REFUNDED),
        closed-at: stacks-block-height
      })
    )

    (if release
      (try! (as-contract
        (stx-transfer? (get amount escrow) (as-contract tx-sender) (get beneficiary escrow))
      ))
      (try! (as-contract
        (stx-transfer? (get amount escrow) (as-contract tx-sender) (get depositor escrow))
      ))
    )

    (print {
      event:     "dispute-resolved",
      escrow-id: escrow-id,
      arbiter:   tx-sender,
      released:  release,
      amount:    (get amount escrow)
    })
    (ok true)
  )
)

;; ============================================================
;; POOL LIFECYCLE MANAGEMENT
;; ============================================================

;; Creator deactivates a pool and recovers any unallocated (uncommitted) STX.
;; For vesting pools: unallocated = total - sum of all beneficiary allocations.
;; For staged pools: unallocated = total - sum of all defined stage amounts.
(define-public (deactivate-pool (pool-id uint))
  (let (
    (pool        (unwrap! (map-get? pools { pool-id: pool-id }) ERR-POOL-NOT-FOUND))
    (unallocated (- (get total-amount pool) (get released-amount pool)))
  )
    (asserts! (is-eq (get creator pool) tx-sender) ERR-NOT-AUTHORIZED)
    (asserts! (get active pool)                    ERR-POOL-INACTIVE)

    (map-set pools
      { pool-id: pool-id }
      (merge pool { active: false })
    )

    ;; Return uncommitted balance to creator if any
    (if (> unallocated u0)
      (try! (as-contract (stx-transfer? unallocated (as-contract tx-sender) tx-sender)))
      true
    )

    (print {
      event:       "pool-deactivated",
      pool-id:     pool-id,
      creator:     tx-sender,
      unallocated: unallocated
    })
    (ok unallocated)
  )
)

;; ============================================================
;; READ-ONLY FUNCTIONS
;; ============================================================

(define-read-only (get-pool (pool-id uint))
  (map-get? pools { pool-id: pool-id })
)

(define-read-only (get-pool-beneficiary (pool-id uint) (who principal))
  (map-get? pool-beneficiaries { pool-id: pool-id, beneficiary: who })
)

(define-read-only (get-pool-stage (pool-id uint) (stage-index uint))
  (map-get? pool-stages { pool-id: pool-id, stage-index: stage-index })
)

(define-read-only (get-pool-stage-count (pool-id uint))
  (default-to { count: u0 } (map-get? pool-stage-count { pool-id: pool-id }))
)

(define-read-only (get-pool-beneficiary-count (pool-id uint))
  (default-to { count: u0 } (map-get? pool-beneficiary-count { pool-id: pool-id }))
)

(define-read-only (get-escrow (escrow-id uint))
  (map-get? escrows { escrow-id: escrow-id })
)

;; Returns the amount of STX claimable right now by a vesting beneficiary.
(define-read-only (get-claimable-vested (pool-id uint) (who principal))
  (match (map-get? pools { pool-id: pool-id })
    pool
    (match (map-get? pool-beneficiaries { pool-id: pool-id, beneficiary: who })
      bdata
      (let (
        (vested    (calc-linear-vested
                     (get allocated-amount bdata)
                     (get start-height pool)
                     (get end-height   pool)
                     (get cliff-height pool)))
        (claimable (- vested (get claimed-amount bdata)))
      )
        (ok claimable)
      )
      ERR-BENEFICIARY-NOT-FOUND
    )
    ERR-POOL-NOT-FOUND
  )
)

;; Returns whether a given stage is currently claimable and its metadata.
(define-read-only (get-stage-status (pool-id uint) (stage-index uint))
  (match (map-get? pool-stages { pool-id: pool-id, stage-index: stage-index })
    stage
    (ok {
      claimable:     (and (not (get claimed stage))
                         (>= stacks-block-height (get unlock-height stage))),
      stage-amount:  (get stage-amount stage),
      unlock-height: (get unlock-height stage),
      claimed:       (get claimed stage),
      claimed-at:    (get claimed-at stage)
    })
    ERR-STAGE-NOT-FOUND
  )
)

;; Returns full vesting progress for a beneficiary in basis-point precision.
(define-read-only (get-vesting-progress (pool-id uint) (who principal))
  (match (map-get? pools { pool-id: pool-id })
    pool
    (match (map-get? pool-beneficiaries { pool-id: pool-id, beneficiary: who })
      bdata
      (let (
        (allocated  (get allocated-amount bdata))
        (claimed    (get claimed-amount   bdata))
        (vested     (calc-linear-vested
                      allocated
                      (get start-height pool)
                      (get end-height   pool)
                      (get cliff-height pool)))
        (pct-vested (if (> allocated u0)
                      (/ (* vested BASIS-POINTS) allocated)
                      u0))
      )
        (ok {
          allocated:      allocated,
          vested:         vested,
          claimed:        claimed,
          claimable:      (- vested claimed),
          pct-vested-bp:  pct-vested,
          cliff-reached:  (>= stacks-block-height (get cliff-height pool)),
          fully-vested:   (>= stacks-block-height (get end-height   pool))
        })
      )
      ERR-BENEFICIARY-NOT-FOUND
    )
    ERR-POOL-NOT-FOUND
  )
)

;; Returns whether a stage's unlock height has been passed.
(define-read-only (is-stage-unlocked (pool-id uint) (stage-index uint))
  (match (map-get? pool-stages { pool-id: pool-id, stage-index: stage-index })
    stage (ok (>= stacks-block-height (get unlock-height stage)))
    ERR-STAGE-NOT-FOUND
  )
)

;; Returns global contract info and counters.
(define-read-only (get-contract-info)
  (ok {
    owner:                CONTRACT-OWNER,
    paused:               (var-get contract-paused),
    protocol-fee-bp:      (var-get protocol-fee-bp),
    fee-recipient:        (var-get fee-recipient),
    total-fees-collected: (var-get total-fees-collected),
    pool-count:           (var-get pool-nonce),
    escrow-count:         (var-get escrow-nonce)
  })
)
