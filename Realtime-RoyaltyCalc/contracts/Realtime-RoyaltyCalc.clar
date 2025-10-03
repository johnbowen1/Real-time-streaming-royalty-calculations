;; Streaming Royalty Distribution Contract
;; Real-time royalty calculations for content streams

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-insufficient-balance (err u103))
(define-constant err-invalid-amount (err u104))
(define-constant err-invalid-percentage (err u105))
(define-constant err-unauthorized (err u106))

;; Data Variables
(define-data-var platform-fee-percentage uint u5) ;; 5% platform fee
(define-data-var total-streams uint u0)

;; Data Maps
(define-map content-creators
    principal
    {
        total-earned: uint,
        total-streams: uint,
        registered: bool
    }
)

(define-map content-items
    uint ;; content-id
    {
        creator: principal,
        title: (string-ascii 100),
        price-per-stream: uint, ;; in micro-STX
        total-streams: uint,
        total-earned: uint,
        active: bool
    }
)

(define-map royalty-splits
    {content-id: uint, beneficiary: principal}
    {
        percentage: uint, ;; out of 100
        total-earned: uint
    }
)

(define-map stream-records
    {content-id: uint, listener: principal}
    {
        stream-count: uint,
        total-paid: uint
    }
)

(define-map creator-balances
    principal
    uint
)

;; Content ID counter
(define-data-var next-content-id uint u1)

;; Read-only functions
(define-read-only (get-content-info (content-id uint))
    (map-get? content-items content-id)
)

(define-read-only (get-creator-info (creator principal))
    (map-get? content-creators creator)
)

(define-read-only (get-royalty-split (content-id uint) (beneficiary principal))
    (map-get? royalty-splits {content-id: content-id, beneficiary: beneficiary})
)

(define-read-only (get-stream-record (content-id uint) (listener principal))
    (map-get? stream-records {content-id: content-id, listener: listener})
)

(define-read-only (get-creator-balance (creator principal))
    (default-to u0 (map-get? creator-balances creator))
)

(define-read-only (get-platform-fee)
    (var-get platform-fee-percentage)
)

(define-read-only (calculate-royalty-distribution (content-id uint) (stream-price uint))
    (let
        (
            (platform-fee (/ (* stream-price (var-get platform-fee-percentage)) u100))
            (creator-amount (- stream-price platform-fee))
        )
        {
            platform-fee: platform-fee,
            creator-amount: creator-amount,
            total: stream-price
        }
    )
)

;; Public functions

;; Register as a content creator
(define-public (register-creator)
    (let
        (
            (existing-creator (map-get? content-creators tx-sender))
        )
        (asserts! (is-none existing-creator) err-already-exists)
        (ok (map-set content-creators tx-sender
            {
                total-earned: u0,
                total-streams: u0,
                registered: true
            }
        ))
    )
)

;; Create new content item
(define-public (create-content (title (string-ascii 100)) (price-per-stream uint))
    (let
        (
            (content-id (var-get next-content-id))
            (creator-info (map-get? content-creators tx-sender))
        )
        (asserts! (is-some creator-info) err-unauthorized)
        (asserts! (> price-per-stream u0) err-invalid-amount)
        
        (map-set content-items content-id
            {
                creator: tx-sender,
                title: title,
                price-per-stream: price-per-stream,
                total-streams: u0,
                total-earned: u0,
                active: true
            }
        )
        
        (var-set next-content-id (+ content-id u1))
        (ok content-id)
    )
)

;; Add royalty split for collaborators
(define-public (add-royalty-split (content-id uint) (beneficiary principal) (percentage uint))
    (let
        (
            (content (unwrap! (map-get? content-items content-id) err-not-found))
        )
        (asserts! (is-eq tx-sender (get creator content)) err-unauthorized)
        (asserts! (<= percentage u100) err-invalid-percentage)
        
        (ok (map-set royalty-splits 
            {content-id: content-id, beneficiary: beneficiary}
            {
                percentage: percentage,
                total-earned: u0
            }
        ))
    )
)

;; Stream content (listener pays for stream)
(define-public (stream-content (content-id uint))
    (let
        (
            (content (unwrap! (map-get? content-items content-id) err-not-found))
            (price (get price-per-stream content))
            (creator (get creator content))
            (platform-fee (/ (* price (var-get platform-fee-percentage)) u100))
            (creator-amount (- price platform-fee))
        )
        (asserts! (get active content) err-not-found)
        (asserts! (> price u0) err-invalid-amount)
        
        ;; Transfer payment from listener
        (try! (stx-transfer? price tx-sender (as-contract tx-sender)))
        
        ;; Update content stats
        (map-set content-items content-id
            (merge content {
                total-streams: (+ (get total-streams content) u1),
                total-earned: (+ (get total-earned content) price)
            })
        )
        
        ;; Update creator balance
        (map-set creator-balances creator
            (+ (get-creator-balance creator) creator-amount)
        )
        
        ;; Update creator stats
        (match (map-get? content-creators creator)
            creator-data (map-set content-creators creator
                {
                    total-earned: (+ (get total-earned creator-data) creator-amount),
                    total-streams: (+ (get total-streams creator-data) u1),
                    registered: true
                }
            )
            false
        )
        
        ;; Update stream record
        (match (map-get? stream-records {content-id: content-id, listener: tx-sender})
            existing-record (map-set stream-records 
                {content-id: content-id, listener: tx-sender}
                {
                    stream-count: (+ (get stream-count existing-record) u1),
                    total-paid: (+ (get total-paid existing-record) price)
                }
            )
            (map-set stream-records 
                {content-id: content-id, listener: tx-sender}
                {
                    stream-count: u1,
                    total-paid: price
                }
            )
        )
        
        ;; Update global stats
        (var-set total-streams (+ (var-get total-streams) u1))
        
        (ok {
            content-id: content-id,
            amount-paid: price,
            creator-earned: creator-amount,
            platform-fee: platform-fee
        })
    )
)

;; Distribute royalties to collaborators
(define-public (distribute-royalty (content-id uint) (beneficiary principal))
    (let
        (
            (content (unwrap! (map-get? content-items content-id) err-not-found))
            (creator (get creator content))
            (split-info (unwrap! (map-get? royalty-splits {content-id: content-id, beneficiary: beneficiary}) err-not-found))
            (creator-balance (get-creator-balance creator))
            (royalty-amount (/ (* creator-balance (get percentage split-info)) u100))
        )
        (asserts! (is-eq tx-sender creator) err-unauthorized)
        (asserts! (>= creator-balance royalty-amount) err-insufficient-balance)
        
        ;; Deduct from creator balance
        (map-set creator-balances creator (- creator-balance royalty-amount))
        
        ;; Add to beneficiary balance
        (map-set creator-balances beneficiary
            (+ (get-creator-balance beneficiary) royalty-amount)
        )
        
        ;; Update split info
        (map-set royalty-splits 
            {content-id: content-id, beneficiary: beneficiary}
            (merge split-info {
                total-earned: (+ (get total-earned split-info) royalty-amount)
            })
        )
        
        (ok royalty-amount)
    )
)

;; Withdraw earnings
(define-public (withdraw-earnings (amount uint))
    (let
        (
            (balance (get-creator-balance tx-sender))
        )
        (asserts! (>= balance amount) err-insufficient-balance)
        (asserts! (> amount u0) err-invalid-amount)
        
        ;; Update balance
        (map-set creator-balances tx-sender (- balance amount))
        
        ;; Transfer STX
        (try! (as-contract (stx-transfer? amount tx-sender tx-sender)))
        
        (ok amount)
    )
)

;; Toggle content active status
(define-public (toggle-content-status (content-id uint))
    (let
        (
            (content (unwrap! (map-get? content-items content-id) err-not-found))
        )
        (asserts! (is-eq tx-sender (get creator content)) err-unauthorized)
        
        (ok (map-set content-items content-id
            (merge content {active: (not (get active content))})
        ))
    )
)

;; Admin function to update platform fee
(define-public (update-platform-fee (new-fee uint))
    (begin
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (asserts! (<= new-fee u20) err-invalid-percentage) ;; Max 20% fee
        (ok (var-set platform-fee-percentage new-fee))
    )
)