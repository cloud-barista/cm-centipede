package db

import (
	"fmt"
	"net"
	"net/url"
	"strings"
	"time"

	"github.com/cloud-barista/cm-centipede/pkg/config"
	"github.com/rs/zerolog/log"
	"gorm.io/driver/postgres"
	"gorm.io/gorm"
)

// Connection pool limits for PostgreSQL. The metadata store sees light,
// short queries, so a small pool is enough.
const (
	pgMaxOpenConns    = 10
	pgMaxIdleConns    = 5
	pgConnMaxLifetime = 30 * time.Minute
)

// createNocaseCollation gives PostgreSQL the "nocase" collation the
// Migration.Name column declares for SQLite, so the same struct tag works on
// both and the unique index on name stays case-insensitive. It must run before
// AutoMigrate creates that column.
const createNocaseCollation = `CREATE COLLATION IF NOT EXISTS nocase ` +
	`(provider = icu, locale = 'und-u-ks-level2', deterministic = false)`

// openPostgres connects to PostgreSQL, creates the nocase collation and sets
// up the connection pool.
func openPostgres(gormCfg *gorm.Config) (*gorm.DB, error) {
	pc := config.Conf.DB.Postgres

	dsn, err := postgresDSN(pc)
	if err != nil {
		return nil, err
	}

	db, err := gorm.Open(postgres.Open(dsn), gormCfg)
	if err != nil {
		return nil, fmt.Errorf("open postgres at %s (database %s): %w", pc.Endpoint, pc.Database, err)
	}

	sqlDB, err := db.DB()
	if err != nil {
		return nil, fmt.Errorf("get underlying sql.DB: %w", err)
	}
	sqlDB.SetMaxOpenConns(pgMaxOpenConns)
	sqlDB.SetMaxIdleConns(pgMaxIdleConns)
	sqlDB.SetConnMaxLifetime(pgConnMaxLifetime)

	if err := db.Exec(createNocaseCollation).Error; err != nil {
		_ = sqlDB.Close()
		return nil, fmt.Errorf("create collation nocase (needs PostgreSQL 12+ with ICU, "+
			"and CREATE privilege on the schema): %w", err)
	}

	log.Info().Str("endpoint", pc.Endpoint).Str("database", pc.Database).Msg("PostgreSQL database opened")
	return db, nil
}

// postgresDSN builds a URL-form DSN, which escapes any character in the user
// name or password. It never appears in a log or an error, since it carries
// the password.
func postgresDSN(pc config.PostgresConfig) (string, error) {
	endpoint := strings.TrimSpace(pc.Endpoint)
	if _, _, err := net.SplitHostPort(endpoint); err != nil {
		return "", fmt.Errorf("centipede.db.postgres.endpoint must be host:port, got %q: %w", endpoint, err)
	}

	sslmode := strings.TrimSpace(pc.SSLMode)
	if sslmode == "" {
		sslmode = "disable"
	}

	u := url.URL{
		Scheme:   "postgres",
		User:     url.UserPassword(pc.User, pc.Password),
		Host:     endpoint,
		Path:     "/" + pc.Database,
		RawQuery: url.Values{"sslmode": {sslmode}}.Encode(),
	}
	return u.String(), nil
}
