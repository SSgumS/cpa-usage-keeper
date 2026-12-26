package coworkersync

import (
	"context"
	"cpa-usage-keeper/internal/coworkerupstream"
	"errors"
	"fmt"
	"math"
	"os"
	"strings"
	"sync"
	"time"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	sqlite3 "github.com/mattn/go-sqlite3"
	"github.com/sirupsen/logrus"
	"gorm.io/gorm"
)

// Scheduler is the only component connected to Main SQLite. The 60 second
// loop reads id-backstop plus overlap replay per table; web requests never
// touch this path.
// (ref: DL-002, DL-003)
type Scheduler struct {
	sourceMu sync.Mutex
	source   *SourceReader
	opened   os.FileInfo
	closed   bool
	leases   map[*SourceReader]int
	retired  map[*SourceReader]bool
	// verifiedSource is the handle that last passed the continuity probe; a
	// reopened or replaced source is a different pointer and is probed again.
	verifiedSource *SourceReader

	opener     SourceOpener
	mainPath   string
	db         *gorm.DB
	state      *SyncStateStore
	cost       CostCalculator
	committer  UsageEventsCommitter
	rollupGate RollupGate
	startupRan bool

	interval       time.Duration
	readOverlap    time.Duration
	staleAfter     time.Duration
	repairLookback time.Duration
	pageSize       int
	workDir        string
	mainSQLitePath string
	coworkerPath   string
	warmupPricing  func(ctx context.Context) error
	pricingCovers  func(ctx context.Context) bool
	warmupTimeout  time.Duration
	clock          func() time.Time
	afterRound     func()
	// roundCommitted is set when the current round wrote event rows, so the read
	// state refreshes even when a later stage of that round fails.
	roundCommitted bool
	// archiveMoveDue is false only when no row in usage_events waits for the local archive. It saves a
	// scan of the whole table in every round and starts true, because an earlier run may have left rows.
	archiveMoveDue bool
	report         syncReport

	unmirroredLogged map[string]bool

	statusMu sync.RWMutex
	status   RuntimeStatus

	lastErrorMu sync.Mutex
	lastError   string
}

type SchedulerOptions struct {
	Interval       time.Duration
	ReadOverlap    time.Duration
	StaleAfter     time.Duration
	RepairLookback time.Duration // zero keeps repair off; any positive window is legal
	PageSize       int
	// WarmupPricing runs once before the first backfill so freshly inserted
	// events are priced from a real snapshot. Insertion-time cost is immutable,
	// so backfill that ran without a snapshot would stay unpriced forever.
	WarmupPricing func(ctx context.Context) error
	// PricingCovers reports whether the stored snapshot answers for every requested model name or pair. A
	// startup without backfill or reconcile warms up too when it does not, as after an upgrade.
	PricingCovers func(ctx context.Context) bool
	// WorkDir is the service-private data root; staging lives below it.
	WorkDir string
	// MainSQLitePath and CoworkerSQLitePath are compared on every source open
	// so copying a database into itself is rejected before any read.
	MainSQLitePath     string
	CoworkerSQLitePath string
	// PricingWarmupTimeout bounds the single startup pricing attempt; zero
	// uses the 120 second default.
	PricingWarmupTimeout time.Duration
	// Clock supplies the time for summary lines and lane timestamps; nil uses time.Now.
	Clock func() time.Time
	// AfterRound runs after every successful round, after its mirror stage. A
	// failed round runs it only when it committed event rows.
	AfterRound func()
}

func NewScheduler(source *SourceReader, db *gorm.DB, cost CostCalculator, committer UsageEventsCommitter, options SchedulerOptions) *Scheduler {
	scheduler := NewSchedulerWithOpener(nil, db, cost, committer, options)
	scheduler.sourceMu.Lock()
	scheduler.source = source
	if source != nil && source.path != "" {
		if scheduler.mainPath == "" {
			scheduler.mainPath = source.path
		}
		if info, err := os.Stat(source.path); err == nil {
			scheduler.opened = info
		}
	}
	scheduler.sourceMu.Unlock()
	return scheduler
}

// NewSchedulerWithOpener builds a scheduler that opens Main SQLite lazily and
// retries every interval while the source is unavailable.
func NewSchedulerWithOpener(opener SourceOpener, db *gorm.DB, cost CostCalculator, committer UsageEventsCommitter, options SchedulerOptions) *Scheduler {
	if options.PageSize <= 0 {
		options.PageSize = 500
	}
	if options.PricingWarmupTimeout <= 0 {
		options.PricingWarmupTimeout = 120 * time.Second
	}
	if options.Clock == nil {
		options.Clock = time.Now
	}
	scheduler := &Scheduler{
		opener: opener, db: db, state: NewSyncStateStore(db),
		cost: cost, committer: committer,
		interval: options.Interval, readOverlap: options.ReadOverlap,
		staleAfter: options.StaleAfter, repairLookback: options.RepairLookback,
		pageSize: options.PageSize, warmupPricing: options.WarmupPricing,
		pricingCovers: options.PricingCovers,
		workDir:       options.WorkDir, mainSQLitePath: options.MainSQLitePath,
		coworkerPath: options.CoworkerSQLitePath, warmupTimeout: options.PricingWarmupTimeout,
		mainPath: options.MainSQLitePath,
		leases:   map[*SourceReader]int{}, retired: map[*SourceReader]bool{},
		clock: options.Clock, afterRound: options.AfterRound,
		unmirroredLogged: map[string]bool{},
		archiveMoveDue:   true,
		status:           RuntimeStatus{Lanes: newLaneStatuses()},
	}
	// The aggregation runner is the committer and also the pause gate for rollup repair.
	if gate, ok := committer.(RollupGate); ok {
		scheduler.rollupGate = gate
	}
	return scheduler
}

func (s *Scheduler) currentSource() *SourceReader {
	s.sourceMu.Lock()
	defer s.sourceMu.Unlock()
	if s.closed {
		return nil
	}
	return s.source
}

// acquireSource pins the current source for a read so Close/reopen cannot
// close the handle underneath an in-flight operation.
func (s *Scheduler) acquireSource() *SourceReader {
	s.sourceMu.Lock()
	defer s.sourceMu.Unlock()
	if s.closed || s.source == nil {
		return nil
	}
	s.leases[s.source]++
	return s.source
}

func (s *Scheduler) releaseSource(src *SourceReader) {
	if s == nil || src == nil {
		return
	}
	closeNow := false
	s.sourceMu.Lock()
	if s.leases[src] > 1 {
		s.leases[src]--
		s.sourceMu.Unlock()
		return
	}
	delete(s.leases, src)
	if s.retired[src] {
		delete(s.retired, src)
		closeNow = true
	}
	s.sourceMu.Unlock()
	if closeNow {
		_ = src.Close()
	}
}

func (s *Scheduler) installSource(source *SourceReader) os.FileInfo {
	s.sourceMu.Lock()
	defer s.sourceMu.Unlock()
	if s.closed {
		go func() { _ = source.Close() }()
		return nil
	}
	s.source = source
	s.opened = nil
	if s.mainPath == "" && source != nil {
		s.mainPath = source.path
	}
	if s.mainPath != "" {
		if info, err := os.Stat(s.mainPath); err == nil {
			s.opened = info
		}
	}
	return s.opened
}

func (s *Scheduler) dropSource() {
	var closeNow *SourceReader
	s.sourceMu.Lock()
	src := s.source
	s.source = nil
	s.opened = nil
	if src != nil {
		if s.leases[src] == 0 {
			delete(s.leases, src)
			closeNow = src
		} else {
			s.retired[src] = true
		}
	}
	s.sourceMu.Unlock()
	if closeNow != nil {
		_ = closeNow.Close()
	}
}

func (s *Scheduler) sourceIdentityMatches() bool {
	s.sourceMu.Lock()
	defer s.sourceMu.Unlock()
	if s.mainPath == "" {
		return true
	}
	if s.opened == nil {
		return false
	}
	info, err := os.Stat(s.mainPath)
	if err != nil {
		return false
	}
	return os.SameFile(s.opened, info)
}

func (s *Scheduler) Close() error {
	if s == nil {
		return nil
	}
	var closeNow *SourceReader
	s.sourceMu.Lock()
	s.closed = true
	src := s.source
	s.source = nil
	s.opened = nil
	if src != nil {
		if s.leases[src] == 0 {
			delete(s.leases, src)
			closeNow = src
		} else {
			s.retired[src] = true
		}
	}
	s.sourceMu.Unlock()
	s.recordSourceAttempt(false, "", time.Now())
	if closeNow == nil {
		return nil
	}
	return closeNow.Close()
}

// Run opens the source lazily, runs the one-time startup sequence after the
// first successful open, then keeps syncing until ctx cancellation. A missing
// or broken Main database never terminates the process: the scheduler records
// the unavailable status and retries every interval.
func (s *Scheduler) Run(ctx context.Context) error {
	if s.db == nil {
		return fmt.Errorf("coworker sync scheduler is not configured")
	}
	s.markStarted(time.Now())
	if err := CleanupAbandonedStaging(s.workDir); err != nil {
		logrus.WithError(err).Warn("coworker staging cleanup failed")
	}
	s.sourceMu.Lock()
	hasSource := s.source != nil || s.opener != nil
	closed := s.closed
	s.sourceMu.Unlock()
	if !hasSource {
		return fmt.Errorf("coworker sync scheduler is not configured")
	}
	if closed {
		return ErrSourceUnavailable
	}

	for {
		var roundErr error
		roundErr = s.runRound(ctx)
		if roundErr != nil {
			if errors.Is(roundErr, ErrUnknownSourceSchema) {
				// Schema drift fails closed: retain last complete data and keep retrying.
				s.setLastError(roundErr)
				s.setErrorClass(ErrorClassSourceSchema)
				logrus.WithError(roundErr).Warn("coworker source schema rejected; fail closed")
			} else if errors.Is(roundErr, ErrContinuityLost) {
				// Stale cursors must not resume against a replaced source; local rows stay as-is.
				s.setLastError(roundErr)
				logrus.WithError(roundErr).Error("coworker sync halted: source continuity lost; restore the original source or investigate")
			} else if errors.Is(roundErr, ErrSourceUnavailable) || classifySourceError(roundErr) == ErrorClassSourceIO || classifySourceError(roundErr) == ErrorClassSourceUnavailable {
				s.setLastError(roundErr)
				logrus.WithError(roundErr).Warn("coworker source unavailable; retrying next interval")
			} else {
				s.setLastError(roundErr)
				if class := classifySourceError(roundErr); class != "" {
					s.setErrorClass(class)
				}
				logrus.WithError(roundErr).Warn("coworker sync iteration failed")
			}
		}
		select {
		case <-ctx.Done():
			return nil
		case <-time.After(s.interval):
		}
	}
}

func (s *Scheduler) now() time.Time {
	return s.clock()
}

// RunRound performs one sync round now, without waiting for the Run interval.
func (s *Scheduler) RunRound(ctx context.Context) error {
	return s.runRound(ctx)
}

// runRound performs one round and writes its summary line when one is due.
func (s *Scheduler) runRound(ctx context.Context) error {
	startedAt := s.now()
	err := s.runRoundStages(ctx)
	s.recordEventRound(err)
	s.reportRound(startedAt, err)
	return err
}

// runRoundStages ensures the source is open, performs the one-time startup
// sequence if needed, runs the event lanes, then the mirror stage. A failed
// startup or event lane does not skip the mirror stage; it is skipped only when
// the source is gone or continuity is lost. A schema fault stops the event lanes
// before any read, but the mirror stage still runs.
func (s *Scheduler) runRoundStages(ctx context.Context) error {
	s.roundCommitted = false
	if _, err := s.ensureSource(ctx); err != nil {
		return err
	}
	src := s.acquireSource()
	if src == nil {
		return ErrSourceUnavailable
	}
	defer s.releaseSource(src)
	if err := src.ValidateSourceSchema(ctx); err != nil {
		return s.failBeforeEvents(ctx, src, err)
	}
	if err := s.ensureSourceContinuity(ctx, src); err != nil {
		return s.failBeforeEvents(ctx, src, err)
	}
	eventErr := s.runEventStage(ctx, src)
	if !sourceLostError(eventErr) {
		s.runMirrorStage(ctx, src)
	}
	if eventErr != nil {
		if s.roundCommitted {
			s.runAfterRound()
		}
		return eventErr
	}
	s.setLastError(nil)
	s.markSyncSuccess()
	s.runAfterRound()
	return nil
}

// failBeforeEvents ends a round whose event lanes cannot run. Schema drift still
// runs the mirror stage, since mirror tables never read event rows, but first runs
// the continuity checks its intact columns allow; a continuity fault stops the
// round before the mirror stage, as it does with an intact schema. The drifted
// probe is not cached in verifiedSource, so a later round re-checks in full.
func (s *Scheduler) failBeforeEvents(ctx context.Context, src *SourceReader, err error) error {
	if !errors.Is(err, ErrUnknownSourceSchema) {
		s.handleRoundError(err, false)
		return err
	}
	if continuityErr := s.verifySourceContinuity(ctx, src); continuityErr != nil {
		s.handleRoundError(continuityErr, false)
		return continuityErr
	}
	s.handleRoundError(err, false)
	s.runMirrorStage(ctx, src)
	if s.roundCommitted {
		s.runAfterRound()
	}
	return err
}

func (s *Scheduler) runAfterRound() {
	if s.afterRound != nil {
		s.afterRound()
	}
}

// runEventStage runs the startup import until it succeeds once, then the
// incremental event lanes.
func (s *Scheduler) runEventStage(ctx context.Context, src *SourceReader) error {
	if !s.startupRan {
		if err := s.runStartup(ctx, src); err != nil {
			s.handleRoundError(err, true)
			return err
		}
		s.startupRan = true
	}
	err := s.syncOnceWithSource(ctx, src)
	s.handleRoundError(err, false)
	return err
}

// sourceLostError reports whether the event error means main cannot be read at
// all, in which case the mirror stage cannot read it either.
func sourceLostError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, ErrSourceUnavailable) || errors.Is(err, ErrContinuityLost) {
		return true
	}
	class := classifySourceError(err)
	return class == ErrorClassSourceIO || class == ErrorClassSourceUnavailable
}

func (s *Scheduler) handleRoundError(err error, startup bool) {
	if err == nil {
		return
	}
	if errors.Is(err, ErrUnknownSourceSchema) {
		s.setErrorClass(ErrorClassSourceSchema)
		return
	}
	if errors.Is(err, ErrContinuityLost) {
		s.setErrorClass(ErrorClassContinuityLost)
		return
	}
	if errors.Is(err, ErrSameFile) {
		s.dropSource()
		s.recordSourceAttempt(false, ErrorClassSameFile, time.Now())
		return
	}
	if errors.Is(err, ErrStaging) {
		s.setErrorClass(ErrorClassStaging)
		return
	}
	class := classifySourceError(err)
	if class == ErrorClassSourceIO || class == ErrorClassSourceUnavailable || errors.Is(err, ErrSourceUnavailable) {
		s.dropSource()
		if class == "" {
			class = ErrorClassSourceUnavailable
		}
		s.recordSourceAttempt(false, class, time.Now())
		return
	}
	if class == "" && !startup {
		class = ErrorClassSync
	}
	if class != "" {
		s.setErrorClass(class)
	}
}

// ensureSource returns a usable open source, reopening after identity change
// or IO failure. While even the identity check says the file changed, the old
// handle is closed before a new open is attempted.
func (s *Scheduler) ensureSource(ctx context.Context) (*SourceReader, error) {
	if src := s.currentSource(); src != nil {
		if same, err := sameFile(s.mainSQLitePath, s.coworkerPath); err != nil || same {
			s.dropSource()
			s.setLastError(ErrSameFile)
			s.recordSourceAttempt(false, ErrorClassSameFile, time.Now())
			if err != nil {
				return nil, fmt.Errorf("%w: %v", ErrSameFile, err)
			}
			return nil, ErrSameFile
		}
		if s.sourceIdentityMatches() {
			s.recordSourceAttempt(true, "", time.Now())
			return src, nil
		}
		s.dropSource()
		s.recordSourceAttempt(false, ErrorClassSourceIO, time.Now())
	}
	s.sourceMu.Lock()
	opener := s.opener
	closed := s.closed
	s.sourceMu.Unlock()
	if closed {
		return nil, ErrSourceUnavailable
	}
	if opener == nil {
		s.recordSourceAttempt(false, ErrorClassSourceUnavailable, time.Now())
		return nil, ErrSourceUnavailable
	}
	attemptAt := time.Now()
	if same, err := sameFile(s.mainSQLitePath, s.coworkerPath); err != nil {
		s.recordSourceAttempt(false, ErrorClassSameFile, attemptAt)
		return nil, fmt.Errorf("%w: %v", ErrSameFile, err)
	} else if same {
		s.setLastError(ErrSameFile)
		s.recordSourceAttempt(false, ErrorClassSameFile, attemptAt)
		return nil, ErrSameFile
	}
	src, err := opener(ctx)
	if err != nil {
		class := classifySourceError(err)
		if class == "" {
			class = ErrorClassSourceUnavailable
		}
		s.setLastError(err)
		s.recordSourceAttempt(false, class, attemptAt)
		return nil, err
	}
	if same, err := sameFile(s.mainSQLitePath, s.coworkerPath); err != nil || same {
		_ = src.Close()
		s.setLastError(ErrSameFile)
		s.recordSourceAttempt(false, ErrorClassSameFile, attemptAt)
		if err != nil {
			return nil, fmt.Errorf("%w: %v", ErrSameFile, err)
		}
		return nil, ErrSameFile
	}
	s.installSource(src)
	s.setLastError(nil)
	s.recordSourceAttempt(true, "", attemptAt)
	return src, nil
}

// runStartup runs reconcile, bounded pricing warmup, initial backfill and
// one-shot repair once after the first successful source open. Pricing
// failure is logged but never blocks data transfer.
func (s *Scheduler) runStartup(ctx context.Context, _ *SourceReader) error {
	needsReconcile, err := s.state.NeedsReconcile()
	if err != nil {
		return fmt.Errorf("check reconcile state: %w", err)
	}
	needsBackfill, err := s.isInitialBackfillNeeded()
	if err != nil {
		return err
	}
	warmup := needsReconcile || needsBackfill
	if !warmup && s.pricingCovers != nil {
		warmup = !s.pricingCovers(ctx)
	}
	if warmup && s.warmupPricing != nil {
		if err := s.runPricingWarmup(ctx); err != nil {
			s.setErrorClass(ErrorClassPricing)
			logrus.WithError(err).Warn("coworker pricing warmup failed; continuing startup data transfer")
		}
	}
	if needsReconcile {
		if err := s.reconcileAffectedTables(ctx); err != nil {
			return fmt.Errorf("startup reconcile: %w", err)
		}
	}
	if needsBackfill {
		if err := s.initialBackfill(ctx); err != nil {
			return fmt.Errorf("initial backfill: %w", err)
		}
	}
	if s.repairLookback > 0 {
		if err := s.repairLookbackInterval(ctx, s.repairLookback); err != nil {
			logrus.WithError(err).Error("coworker sync repair window failed; continuing incremental")
			if s.isSourceIOError(err) || errors.Is(err, ErrSourceUnavailable) {
				return err
			}
		}
	}
	return nil
}

// runPricingWarmup performs one bounded pricing attempt. The timeout caps the
// attempt at 120s by default; failure returns promptly on an outage instead of
// blocking startup behind a retry loop.
func (s *Scheduler) runPricingWarmup(ctx context.Context) error {
	timeout := s.warmupTimeout
	if timeout <= 0 {
		timeout = 120 * time.Second
	}
	warmupCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	done := make(chan error, 1)
	go func() { done <- s.warmupPricing(warmupCtx) }()
	select {
	case err := <-done:
		return err
	case <-warmupCtx.Done():
		return warmupCtx.Err()
	}
}

func (s *Scheduler) isSourceIOError(err error) bool {
	return classifySourceError(err) == ErrorClassSourceIO
}

func classifySourceError(err error) string {
	if err == nil {
		return ""
	}
	if errors.Is(err, ErrSameFile) {
		return ErrorClassSameFile
	}
	if errors.Is(err, ErrUnknownSourceSchema) {
		return ErrorClassSourceSchema
	}
	if errors.Is(err, ErrStaging) {
		return ErrorClassStaging
	}
	if errors.Is(err, ErrSourceUnavailable) {
		return ErrorClassSourceUnavailable
	}
	if errors.Is(err, os.ErrNotExist) || errors.Is(err, os.ErrPermission) || errors.Is(err, os.ErrClosed) {
		return ErrorClassSourceUnavailable
	}
	var sqliteErr sqlite3.Error
	if errors.As(err, &sqliteErr) {
		switch sqliteErr.Code {
		case sqlite3.ErrCantOpen, sqlite3.ErrPerm:
			return ErrorClassSourceUnavailable
		case sqlite3.ErrIoErr, sqlite3.ErrReadonly, sqlite3.ErrNotADB, sqlite3.ErrCorrupt, sqlite3.ErrFull:
			return ErrorClassSourceIO
		}
	}
	msg := strings.ToLower(err.Error())
	for _, needle := range []string{"unable to open database", "no such file", "permission denied"} {
		if strings.Contains(msg, needle) {
			return ErrorClassSourceUnavailable
		}
	}
	for _, needle := range []string{"disk i/o error", "readonly database", "database is locked"} {
		if strings.Contains(msg, needle) {
			return ErrorClassSourceIO
		}
	}
	return ""
}

func (s *Scheduler) setLastError(err error) {
	s.lastErrorMu.Lock()
	defer s.lastErrorMu.Unlock()
	if err == nil {
		s.lastError = ""
		return
	}
	s.lastError = err.Error()
}

// syncOnce performs one incremental round across both event tables.
func (s *Scheduler) syncOnce(ctx context.Context) error {
	src := s.acquireSource()
	if src == nil {
		return ErrSourceUnavailable
	}
	defer s.releaseSource(src)
	if err := src.ValidateSourceSchema(ctx); err != nil {
		return err
	}
	if err := s.ensureSourceContinuity(ctx, src); err != nil {
		return err
	}
	return s.syncOnceWithSource(ctx, src)
}

func (s *Scheduler) syncOnceWithSource(ctx context.Context, src *SourceReader) error {
	hasArchive, err := src.HasArchive(ctx)
	if err != nil {
		return err
	}
	tables := []string{"usage_events"}
	if hasArchive {
		tables = append(tables, "usage_events_archive")
	}
	for _, table := range tables {
		if err := s.syncTableWithSource(ctx, src, table); err != nil {
			return err
		}
	}
	return s.archiveEvents(ctx, src, time.Now())
}

func (s *Scheduler) syncTable(ctx context.Context, table string) error {
	src := s.acquireSource()
	if src == nil {
		return ErrSourceUnavailable
	}
	defer s.releaseSource(src)
	return s.syncTableWithSource(ctx, src, table)
}

func (s *Scheduler) syncTableWithSource(ctx context.Context, src *SourceReader, table string) error {
	cursor, found, err := s.state.Cursor(table)
	if err != nil {
		return err
	}
	// 本轮 id 下界在读取前冻结：时间戳与插入序存在倒置，若按时间序翻页推进下界，
	// 时间戳更靠后但 id 更小的行会在两个谓词上同时出局；逐页推进游标同样禁止，
	// 崩溃只留半轮却已推进的游标会让重叠窗口外的未读行永远无法重放。
	var roundFloor int64
	if found {
		roundFloor = cursor.LastProcessedID
	}

	// 规格要求两个彼此独立的扫描，而不是一个混合谓词：
	//   1) id 兜底：严格按 id 升序，id 单调于插入序，不存在任何"排在 keyset 后面"
	//      的源行，因此结构上无损——即便时间戳倒置远超重放窗口也不会漏。
	//   2) 时间重放：只覆盖重放窗口，按 (timestamp,id) 翻页，负责补齐晚到但 id
	//      较小的行与地址移动行；它是冗余回放，不是唯一保险。
	// 结果按 canonical source_event_id 去重收敛，写列冲突语义不变。
	maxSeenID, err := s.syncLaneByIDWithSource(ctx, src, table, roundFloor)
	if err != nil {
		return err
	}
	if err := s.replayLaneWindowWithSource(ctx, src, table, time.Now().Add(-s.readOverlap), roundFloor, maxSeenID); err != nil {
		return err
	}

	// 整轮验证完成才发布检查点：崩溃则下轮从冻结下界完整重放，upsert 幂等
	// 保证重放收敛。零行有效轮次同样写入——last_success_at 是新鲜度读模型，
	// 空转也得刷新，否则空闲 lane 会被误报过期。
	return s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		return advanceCursorTx(tx, table, maxSeenID, time.Now())
	})
}

// syncLaneByID drains the lossless id-ordered backstop for one lane and returns
// the highest source id observed.
func (s *Scheduler) syncLaneByIDWithSource(ctx context.Context, src *SourceReader, table string, afterID int64) (int64, error) {
	maxSeenID := afterID
	for {
		batch, err := src.ReadEventsByIDAfter(ctx, table, afterID, s.pageSize)
		if err != nil {
			return 0, err
		}
		if len(batch) == 0 {
			return maxSeenID, nil
		}
		if err := s.upsertBatch(ctx, table, batch); err != nil {
			return 0, err
		}
		for _, event := range batch {
			if event.ID > afterID {
				afterID = event.ID
			}
			if event.ID > maxSeenID {
				maxSeenID = event.ID
			}
		}
		if len(batch) < s.pageSize {
			return maxSeenID, nil
		}
	}
}

// replayLaneWindow re-reads the overlap window by (timestamp,id) until the
// keyset passes the round's high-water mark, then stops: rows above that mark
// arrived during this round and belong to the next id scan. The redundant
// re-read is what makes late arrivals visible without ever advancing the floor.
func (s *Scheduler) replayLaneWindowWithSource(ctx context.Context, src *SourceReader, table string, since time.Time, roundFloor, highWaterID int64) error {
	var keysetTimestamp string
	var keysetID int64
	for {
		batch, err := src.ReadEventsAfter(ctx, table, math.MaxInt64, since, keysetTimestamp, keysetID, s.pageSize)
		if err != nil {
			return err
		}
		if len(batch) == 0 {
			return nil
		}
		// id 兜底扫描已经覆盖的行不必重写：窗口回放只补晚到/移动的行。
		fresh := make([]SourceEvent, 0, len(batch))
		for _, event := range batch {
			if event.ID > highWaterID {
				continue
			}
			fresh = append(fresh, event)
		}
		if len(fresh) > 0 {
			if err := s.upsertBatch(ctx, table, fresh); err != nil {
				return err
			}
		}
		last := batch[len(batch)-1]
		keysetTimestamp, keysetID = last.timestampRaw, last.ID
		if len(batch) < s.pageSize {
			return nil
		}
	}
}

// upsertBatch writes one source batch in its own transaction, deliberately
// without touching the lane cursor; notification is post-commit only.
func (s *Scheduler) upsertBatch(ctx context.Context, table string, batch []SourceEvent) error {
	committed, err := s.commitBatch(ctx, table, batch)
	if err != nil {
		return err
	}
	if s.committer != nil && len(committed) > 0 {
		s.committer.NotifyUsageEventsCommitted(committed)
	}
	return nil
}

// isInitialBackfillNeeded keys on cursor absence rather than row count: the
// lane cursor is written only after a lane is copied completely, so a missing
// cursor always means backfill never finished — including after a crash that
// left committed rows behind. Re-running backfill is safe because upserts are
// idempotent and insertion-time pricing is immutable on conflicts.
func (s *Scheduler) isInitialBackfillNeeded() (bool, error) {
	_, foundActive, err := s.state.Cursor("usage_events")
	if err != nil {
		return false, err
	}
	return !foundActive, nil
}

// initialBackfill stages an online-backup copy and bulk-copies every row;
// this is the ONLY normal path besides reconcile that uses a snapshot.
// Commits are paced by the page size, so backfill reaches the aggregation
// runner in bounded batches instead of one burst.
func (s *Scheduler) initialBackfill(ctx context.Context) error {
	src := s.acquireSource()
	if src == nil {
		return ErrSourceUnavailable
	}
	defer s.releaseSource(src)
	snapshot, err := NewBackupSnapshot(ctx, src, s.workDir)
	if err != nil {
		return err
	}
	defer snapshot.Close()
	staged, err := snapshot.OpenStagedCopy()
	if err != nil {
		return err
	}
	defer staged.Close()

	stagedHasArchive, err := staged.HasArchive(ctx)
	if err != nil {
		return err
	}
	for _, table := range []string{"usage_events", "usage_events_archive"} {
		if table == "usage_events_archive" && !stagedHasArchive {
			continue
		}
		if err := s.backfillTable(ctx, staged, table); err != nil {
			return err
		}
	}
	return nil
}

// backfillTable copies one lane in paced page transactions. Cursors must NOT
// advance per page: batches are timestamp-ordered, so a mid-backfill crash
// with a half-advanced cursor would strand unprocessed rows below it forever —
// outside the overlap window nothing would ever re-read them, violating the
// crash-must-replay invariant. The lane cursor is written exactly once after
// the final page, turning cursor presence into the backfill completion marker.
func (s *Scheduler) backfillTable(ctx context.Context, staged *SourceReader, table string) error {
	var afterID int64
	var keysetTimestamp string
	var keysetID int64
	for {
		batch, err := staged.ReadEventsAfter(ctx, table, afterID, time.Time{}, keysetTimestamp, keysetID, s.pageSize)
		if err != nil {
			return err
		}
		if len(batch) == 0 {
			break
		}
		committed, err := s.commitBatch(ctx, table, batch)
		if err != nil {
			return err
		}
		if s.committer != nil && len(committed) > 0 {
			s.committer.NotifyUsageEventsCommitted(committed)
		}
		last := batch[len(batch)-1]
		keysetTimestamp, keysetID = last.timestampRaw, last.ID
		for _, event := range batch {
			if event.ID > afterID {
				afterID = event.ID
			}
		}
		if len(batch) < s.pageSize {
			break
		}
	}
	// 游标以暂存副本的最大 id 为界：快照可能落后于在线源，落后部分由
	// 增量同步的 id 兜底补齐，绝不能把没复制的行标记成已处理。
	maxID, err := staged.ReadMaxID(ctx, table)
	if err != nil {
		return err
	}
	return s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		return advanceCursorTx(tx, table, maxID, time.Now())
	})
}

// reconcileAffectedTables replaces affected tables transactionally from a
// fresh snapshot, then incremental sync resumes from the cursor.
func (s *Scheduler) reconcileAffectedTables(ctx context.Context) error {
	src := s.acquireSource()
	if src == nil {
		return ErrSourceUnavailable
	}
	defer s.releaseSource(src)
	snapshot, err := NewBackupSnapshot(ctx, src, s.workDir)
	if err != nil {
		return err
	}
	defer snapshot.Close()
	staged, err := snapshot.OpenStagedCopy()
	if err != nil {
		return err
	}
	defer staged.Close()
	hasArchive, err := staged.HasArchive(ctx)
	if err != nil {
		return err
	}
	tables := []string{"usage_events"}
	if hasArchive {
		tables = append(tables, "usage_events_archive")
	}
	// 幻影判定必须以两条 lane 的并集为准：source_event_id 身份跨 lane 全局唯一，
	// 行在源里从 hot 移到 archive 是常态生命周期。若按 lane 各自删除，被移行的
	// 事件会在 hot lane 被当成幻影删除、再由 archive lane 按当前快照重新插入——
	// 插入时费用历史被重写，行 id 变更新增水位之上还会被聚合器重复计数。因此
	// 两条 lane 的 upsert 与并集幻影删除必须在同一个事务里完成。
	if err := s.replaceTablesFromStaged(ctx, staged, tables); err != nil {
		return err
	}
	for _, table := range tables {
		// 游标以暂存副本的最大 id 为界：快照可能落后于在线源，落后部分由
		// 增量同步的 id 兜底补齐，绝不能把没复制的行标记成已处理。
		maxID, err := staged.ReadMaxID(ctx, table)
		if err != nil {
			return err
		}
		// 每条被替换的 lane 都必须写入本代 adapter 版本；漏掉 archive lane
		// 会让旧版本残留，NeedsReconcile 在每次启动时反复触发全量 reconcile。
		if err := s.state.MarkReconciled(table, maxID, time.Now()); err != nil {
			return err
		}
	}
	return nil
}

// repairLookbackInterval re-reads exactly the configured window and upserts it
// in paged transactions; insertion-time cost history survives by canonical id.
func (s *Scheduler) repairLookbackInterval(ctx context.Context, lookback time.Duration) error {
	return s.repairInterval(ctx, lookback)
}

// replaceTablesFromStaged rebuilds every affected lane in ONE transaction.
// There is deliberately no delete-all: wiping lanes first would reprice every
// historical row with the current snapshot, violating insertion-time cost
// immutability. Rows upsert in place — conflicts preserve immutable pricing —
// and only phantoms absent from the UNION of all source lanes are removed,
// because lane moves (hot ↔ archive) are the source's routine lifecycle and
// must never cost a row its identity, cost history, or row id.
func (s *Scheduler) replaceTablesFromStaged(ctx context.Context, staged *SourceReader, tables []string) error {
	counts := make(map[string]int64, len(tables))
	for _, table := range tables {
		count, err := staged.countRows(ctx, table)
		if err != nil {
			return err
		}
		counts[table] = count
	}
	// Reconcile rewrites many lanes in one transaction, so aggregation pauses for its full duration.
	resume, err := s.pauseRollups(ctx, true)
	if err != nil {
		return err
	}
	defer resume()
	changed := repository.NewRollupRepairSet()
	err = s.db.WithContext(ctx).Transaction(func(tx *gorm.DB) error {
		// 暂存 id 并集进连接级临时表：幻影删除必须精确命中“源已不存在”的行，
		// 用 Go 内存承载百万级 id 会破坏事务边界与内存约束。
		if err := tx.Exec(`CREATE TEMP TABLE reconcile_staged_ids (id INTEGER PRIMARY KEY)`).Error; err != nil {
			return fmt.Errorf("create reconcile id staging: %w", err)
		}
		for _, table := range tables {
			var afterID int64
			var keysetTimestamp string
			var keysetID int64
			copied := int64(0)
			for {
				batch, err := staged.ReadEventsAfter(ctx, table, afterID, time.Time{}, keysetTimestamp, keysetID, s.pageSize)
				if err != nil {
					return err
				}
				if len(batch) == 0 {
					break
				}
				last := batch[len(batch)-1]
				keysetTimestamp, keysetID = last.timestampRaw, last.ID
				ids := make([]int64, 0, len(batch))
				for _, source := range batch {
					ids = append(ids, source.ID)
				}
				for start := 0; start < len(ids); start += 500 {
					end := start + 500
					if end > len(ids) {
						end = len(ids)
					}
					chunk := ids[start:end]
					placeholders := strings.TrimSuffix(strings.Repeat("(?),", len(chunk)), ",")
					args := make([]any, 0, len(chunk))
					for _, id := range chunk {
						args = append(args, id)
					}
					if err := tx.Exec(`INSERT OR IGNORE INTO reconcile_staged_ids (id) VALUES `+placeholders, args...).Error; err != nil {
						return fmt.Errorf("stage reconcile ids: %w", err)
					}
				}
				// 全量替换复用同一个事务内 upsert：计费快照、字段映射与冲突语义
				// 只有一份实现，reconcile 不分叉出第二份计价逻辑。
				if err := collectRollupChanges(tx, table, batch, changed); err != nil {
					return err
				}
				if _, err := UpsertEventsTx(tx, s.cost, table, batch); err != nil {
					return err
				}
				for _, source := range batch {
					copied++
					if source.ID > afterID {
						afterID = source.ID
					}
				}
				if len(batch) < s.pageSize {
					break
				}
			}
			// Validation gate: a short copy means the snapshot was torn; abort the
			// whole replacement and keep the previous complete data instead.
			if copied != counts[table] {
				return fmt.Errorf("staged copy count mismatch for %s: copied %d of %d", table, copied, counts[table])
			}
		}
		// 幻影删除按 lane 各自执行，但判定集是全部 lane 的并集：跨 lane 移动
		// 的行身份仍然命中并集，永不误删；upsert 已把 source_table 列收敛到
		// 当前 lane，幻影只剩真正从源消失的行。
		for _, table := range tables {
			for _, localTable := range repository.CoworkerEventTables {
				if err := forEachPhantomPage(tx, localTable, table, func(phantoms []entities.UsageEvent) error {
					for _, phantom := range phantoms {
						if err := changed.AddTimestamp(phantom.Timestamp); err != nil {
							return err
						}
					}
					return nil
				}); err != nil {
					return err
				}
				if err := tx.Exec(fmt.Sprintf(`DELETE FROM %s WHERE source_table = ? AND source_event_id NOT IN (SELECT id FROM reconcile_staged_ids)`, localTable), table).Error; err != nil {
					return fmt.Errorf("delete phantom rows of %s from %s: %w", table, localTable, err)
				}
			}
		}
		if err := repository.RepairCoworkerRollupBuckets(ctx, tx, changed, time.Now()); err != nil {
			return err
		}
		if err := tx.Exec(`DROP TABLE reconcile_staged_ids`).Error; err != nil {
			return fmt.Errorf("drop reconcile id staging: %w", err)
		}
		return nil
	})
	if err != nil {
		return err
	}
	s.archiveMoveDue = true
	// 通知必须分页进行：百万级 lane 一次性装进内存再单脉冲通知会破坏
	// backfill 既有的有界批量节奏。提交后按行 id 分页重读再逐页唤醒，
	// 水位语义与 backfill 完全一致。
	return s.notifyReplacedTables(ctx, tables)
}

// notifyReplacedTables pages committed rows of usage_events per lane in bounded batches and
// wakes the aggregation runner after each page. It runs after commit only —
// the transaction boundary itself never depends on notification.
func (s *Scheduler) notifyReplacedTables(ctx context.Context, tables []string) error {
	if s.committer == nil {
		return nil
	}
	for _, table := range tables {
		var lastID int64
		for {
			var page []entities.UsageEvent
			if err := s.db.WithContext(ctx).
				Where("source_table = ? AND id > ?", table, lastID).
				Order("id ASC").Limit(s.pageSize).Find(&page).Error; err != nil {
				return fmt.Errorf("read committed %s rows for notification: %w", table, err)
			}
			if len(page) == 0 {
				break
			}
			s.committer.NotifyUsageEventsCommitted(page)
			lastID = page[len(page)-1].ID
			if len(page) < s.pageSize {
				break
			}
		}
	}
	return nil
}

// repairInterval performs the one-shot SYNC_REPAIR_LOOKBACK flow: page the
// window, upsert rows so insertion-time cost history stays immutable by
// canonical id, then let incremental sync continue.
// The window is unbounded by design, so reads page with the same keyset
// contract as incremental sync instead of one capped query.
func (s *Scheduler) repairInterval(ctx context.Context, lookback time.Duration) error {
	src := s.acquireSource()
	if src == nil {
		return ErrSourceUnavailable
	}
	defer s.releaseSource(src)
	if completed, err := s.repairCompleted(lookback); err != nil {
		return fmt.Errorf("check repair marker: %w", err)
	} else if completed {
		return nil
	}
	since := time.Now().Add(-lookback)
	hasArchive, err := src.HasArchive(ctx)
	if err != nil {
		return fmt.Errorf("probe archive table: %w", err)
	}
	for _, table := range []string{"usage_events", "usage_events_archive"} {
		if table == "usage_events_archive" && !hasArchive {
			continue
		}
		if err := s.repairTableWithSource(ctx, src, table, since); err != nil {
			return fmt.Errorf("repair %s interval: %w", table, err)
		}
	}
	return s.markRepairCompleted(lookback)
}

// repairTable streams one lane's window in paged upsert transactions. There is
// deliberately no delete+reinsert: deletion adds nothing over upsert for rows
// present in the source (upsert already rewrites every source-mutable column),
// while reinsertion would rewrite immutable insertion-time pricing. Rows the
// source no longer holds are phantoms only a full reconcile may remove.
func (s *Scheduler) repairTableWithSource(ctx context.Context, src *SourceReader, table string, since time.Time) error {
	// afterID 固定为 MaxInt64，让 id 子句永不命中：修复窗口只按时间戳重读
	// 选定区间。用 0 会让 id > 0 吸进整张表，区间替换就退化成全表重写。
	var keysetTimestamp string
	var keysetID int64
	total := 0
	for {
		batch, err := src.ReadEventsAfter(ctx, table, math.MaxInt64, since, keysetTimestamp, keysetID, s.pageSize)
		if err != nil {
			return err
		}
		if len(batch) == 0 {
			break
		}
		committed, err := s.commitBatch(ctx, table, batch)
		if err != nil {
			return err
		}
		// Committed replacement rows still need aggregation wakeup; repair is
		// no exception to the post-commit notification rule.
		if s.committer != nil && len(committed) > 0 {
			s.committer.NotifyUsageEventsCommitted(committed)
		}
		total += len(batch)
		last := batch[len(batch)-1]
		keysetTimestamp, keysetID = last.timestampRaw, last.ID
		if len(batch) < s.pageSize {
			break
		}
	}
	logrus.WithField("rows", total).WithField("table", table).Info("coworker repair window upserted")
	return nil
}

// repairStateTable is the synthetic lane key recording one-shot repair
// completion inside coworker_sync_state; it never collides with a real lane.
const repairStateTable = "__repair__"

// repairCompleted reports whether this exact lookback window already ran to
// completion on this database. Changing the configured window is the explicit
// operator signal that authorizes a new one-shot run.
func (s *Scheduler) repairCompleted(lookback time.Duration) (bool, error) {
	var row CoworkerSyncState
	err := s.db.Where("source_table = ?", repairStateTable).First(&row).Error
	if err != nil {
		if errors.Is(err, gorm.ErrRecordNotFound) {
			return false, nil
		}
		return false, err
	}
	return row.RepairUntilID == int64(lookback), nil
}

func (s *Scheduler) markRepairCompleted(lookback time.Duration) error {
	now := time.Now()
	return s.db.Exec(`INSERT INTO coworker_sync_state (source_table, last_processed_id, last_success_at, adapter_version, repair_until_id, updated_at)
		VALUES (?, 0, ?, ?, ?, ?)
		ON CONFLICT(source_table) DO UPDATE SET
			last_success_at = excluded.last_success_at,
			repair_until_id = excluded.repair_until_id,
			updated_at = excluded.updated_at`,
		repairStateTable, now, AdapterVersion, int64(lookback), now).Error
}

// DistinctRequestedPairs exposes Main's distinct (requested, backend) pairs for the pricing union;
// a closed or unavailable source returns ErrSourceUnavailable.
func (s *Scheduler) DistinctRequestedPairs(ctx context.Context) ([]coworkerupstream.EffectiveBackendPair, error) {
	src := s.acquireSource()
	if src == nil {
		return nil, ErrSourceUnavailable
	}
	defer s.releaseSource(src)
	// Outside a round nothing has validated this handle yet, so the pricing read validates it first.
	if err := src.ValidateSourceSchema(ctx); err != nil {
		return nil, distinctPairsError(err)
	}
	pairs, err := src.ReadDistinctRequestedPairs(ctx, 0)
	if err != nil {
		return nil, distinctPairsError(err)
	}
	return pairs, nil
}

func distinctPairsError(err error) error {
	if class := classifySourceError(err); class == ErrorClassSourceIO {
		return fmt.Errorf("%w: %v", ErrSourceUnavailable, err)
	}
	return err
}

// LastError surfaces the most recent sync failure for status APIs.
func (s *Scheduler) LastError() string {
	s.lastErrorMu.Lock()
	defer s.lastErrorMu.Unlock()
	return s.lastError
}
