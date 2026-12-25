package app

import (
	"context"
	"errors"
	"fmt"

	"cpa-usage-keeper/internal/entities"
	"cpa-usage-keeper/internal/repository"
	"cpa-usage-keeper/internal/service"
	"github.com/sirupsen/logrus"
	"gorm.io/gorm"
)

// refreshCoworkerReadState makes a finished sync round or price settlement visible to
// the cached readers and to live streams. Sync writes never pass through the recent cache's append path,
// so the cache reloads its window and its credential health from the database.
func refreshCoworkerReadState(db *gorm.DB, recent *repository.UsageRecentEventCache, live *service.UsageEventsNotifier) error {
	var errs []error
	if err := recent.ReloadStoredCostEvents(context.Background(), db); err != nil {
		errs = append(errs, fmt.Errorf("reload recent events: %w", err))
	}
	if err := recent.ReloadCredentialHealth(db); err != nil {
		errs = append(errs, fmt.Errorf("reload credential health: %w", err))
	}
	high, err := repository.UsageEventsLiveHighID(db)
	if err != nil {
		errs = append(errs, err)
	} else {
		live.NotifyUsageEventsCommitted([]entities.UsageEvent{{ID: high}})
	}
	return errors.Join(errs...)
}

// logCoworkerReadStateRefresh records a failed refresh without failing its caller.
func logCoworkerReadStateRefresh(err error) {
	if err != nil {
		logrus.WithError(err).Warn("coworker read state refresh failed")
	}
}
