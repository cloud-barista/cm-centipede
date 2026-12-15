package config

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/spf13/viper"
)

const ModuleName = "cm-centipede"

// Conf is the global configuration instance.
var Conf CentipedeConfig

type CentipedeConfig struct {
	Self       SelfConfig       `mapstructure:"self"`
	Honeybee   HoneybeeConfig   `mapstructure:"honeybee"`
	Beetle     BeetleConfig     `mapstructure:"beetle"`
	Tumblebug  TumblebugConfig  `mapstructure:"tumblebug"`
	API        APIConfig        `mapstructure:"api"`
	DB         DBConfig         `mapstructure:"db"`
	Migration  MigrationConfig  `mapstructure:"migration"`
	Encryption EncryptionConfig `mapstructure:"encryption"`
	Logfile    LogfileConfig    `mapstructure:"logfile"`
	Loglevel   string           `mapstructure:"loglevel"`
	Logwriter  string           `mapstructure:"logwriter"`
	Node       NodeConfig       `mapstructure:"node"`
}

type SelfConfig struct {
	Endpoint string `mapstructure:"endpoint"`
}

type HoneybeeConfig struct {
	Endpoint       string `mapstructure:"endpoint"`
	PrivateKeyPath string `mapstructure:"privateKeyPath"`
}

// BeetleConfig holds the cm-beetle REST endpoint and Basic Auth credentials.
// cm-beetle is the only reference source for migration targets: node SSH access
// and object storage both resolve through it.
type BeetleConfig struct {
	Endpoint string `mapstructure:"endpoint"`
	Username string `mapstructure:"username"`
	Password string `mapstructure:"password"`
}

// TumblebugConfig holds the cb-tumblebug REST endpoint used during object
// storage transfers only. data-mig reaches managed buckets through
// cb-tumblebug's ObjectStorage API, so the endpoint is still needed even though
// cb-tumblebug is not a selectable connection source.
type TumblebugConfig struct {
	Endpoint string `mapstructure:"endpoint"`
	Username string `mapstructure:"username"`
	Password string `mapstructure:"password"`
}

type APIConfig struct {
	Allow     AllowConfig `mapstructure:"allow"`
	Auth      AuthConfig  `mapstructure:"auth"`
	Username  string      `mapstructure:"username"`
	Password  string      `mapstructure:"password"`
	RateLimit int         `mapstructure:"rateLimit"`
}

type AllowConfig struct {
	Origins string `mapstructure:"origins"`
}

type AuthConfig struct {
	Enabled bool   `mapstructure:"enabled"`
	Mode    string `mapstructure:"mode"`
}

// Metadata store types accepted in centipede.db.type.
const (
	DBTypePostgres = "postgres"
	DBTypeSQLite   = "sqlite"
)

// DBConfig selects the metadata store and holds the settings of each kind.
// Only the block named by Type is used.
type DBConfig struct {
	// Type is postgres or sqlite. Init lowercases it and fills in postgres when
	// it is empty.
	Type     string         `mapstructure:"type"`
	SQLite   SQLiteConfig   `mapstructure:"sqlite"`
	Postgres PostgresConfig `mapstructure:"postgres"`
}

type SQLiteConfig struct {
	Path string `mapstructure:"path"`
}

type PostgresConfig struct {
	// Endpoint is host:port.
	Endpoint string `mapstructure:"endpoint"`
	Database string `mapstructure:"database"`
	User     string `mapstructure:"user"`
	Password string `mapstructure:"password"`
	SSLMode  string `mapstructure:"sslmode"`
}

// MigrationConfig holds server-wide defaults for migration execution.
type MigrationConfig struct {
	// StagingDir is the local staging root used when a migration request names
	// none. Empty leaves the choice to data-mig: $TMPDIR/datamig-staging, or
	// /tmp/datamig-staging when TMPDIR is unset. Init stores it as an absolute
	// path.
	StagingDir string `mapstructure:"stagingDir"`

	// Concurrency is how many transfers each item runs at once when a migration
	// request names none: 1 to 32, or 0 to leave data-mig's default (4).
	Concurrency int `mapstructure:"concurrency"`
}

type EncryptionConfig struct {
	SecretKey string `mapstructure:"secretKey"`
}

type LogfileConfig struct {
	Path       string `mapstructure:"path"`
	MaxSize    int    `mapstructure:"maxsize"`
	MaxBackups int    `mapstructure:"maxbackups"`
	MaxAge     int    `mapstructure:"maxage"`
}

type NodeConfig struct {
	Env string `mapstructure:"env"`
}

// ExpandTilde expands a leading "~/" to the current user's home directory.
// Go does not expand tilde automatically; paths from config/env must be
// processed through this function before being passed to os/filepath calls.
func ExpandTilde(p string) string {
	if !strings.HasPrefix(p, "~/") {
		return p
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return p
	}
	return filepath.Join(home, p[2:])
}

// RootPath returns the root directory for cm-centipede data.
// Uses CENTIPEDE_ROOT env var if set, otherwise defaults to ~/.cm-centipede.
func RootPath() string {
	if root := os.Getenv("CENTIPEDE_ROOT"); root != "" {
		return root
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return ".cm-centipede"
	}
	return filepath.Join(home, ".cm-centipede")
}

// defaults mirrors every value shipped in conf/cm-centipede.yaml except the
// credentials, so that running without the file behaves as running with it.
// The credentials have no default: the operator has to choose them. Keep the
// two in step when either changes.
var defaults = map[string]any{
	"centipede.self.endpoint":           "localhost:8085",
	"centipede.honeybee.endpoint":       "http://localhost:8081",
	"centipede.honeybee.privateKeyPath": "~/.cm-honeybee/honeybee.key",
	"centipede.beetle.endpoint":         "http://localhost:8056",
	"centipede.tumblebug.endpoint":      "http://localhost:1323",
	"centipede.api.allow.origins":       "*",
	"centipede.api.auth.enabled":        true,
	"centipede.api.auth.mode":           "basic",
	"centipede.api.rateLimit":           20,
	"centipede.db.type":                 DBTypePostgres,
	"centipede.db.sqlite.path":          "./db/cm-centipede.db",
	"centipede.db.postgres.endpoint":    "localhost:5432",
	"centipede.db.postgres.database":    "centipede",
	"centipede.db.postgres.user":        "centipede",
	"centipede.db.postgres.sslmode":     "disable",
	"centipede.migration.stagingDir":    "",
	"centipede.migration.concurrency":   0,
	"centipede.logfile.path":            "./log/cm-centipede.log",
	"centipede.logfile.maxsize":         1000,
	"centipede.logfile.maxbackups":      3,
	"centipede.logfile.maxage":          30,
	"centipede.loglevel":                "info",
	"centipede.logwriter":               "both",
	"centipede.node.env":                "development",
}

// Init loads configuration from the YAML file and applies environment variable overrides.
func Init() {
	v := viper.New()
	v.SetConfigName("cm-centipede")
	v.SetConfigType("yaml")
	v.AddConfigPath(filepath.Join(RootPath(), "conf"))
	v.AddConfigPath("./conf")

	v.SetEnvKeyReplacer(strings.NewReplacer(".", "_"))
	v.AutomaticEnv()

	// Without these, a key the config file does not set falls to its Go zero
	// value, and some zeros are harmful: auth.enabled false opens the API, a
	// rateLimit of 0 refuses every request.
	for key, value := range defaults {
		v.SetDefault(key, value)
	}

	// Explicit env bindings. AutomaticEnv alone does not bind a key that never
	// appears in a config file, so every override is registered by name here.
	_ = v.BindEnv("centipede.self.endpoint", "CENTIPEDE_SELF_ENDPOINT")
	_ = v.BindEnv("centipede.honeybee.endpoint", "CENTIPEDE_HONEYBEE_ENDPOINT")
	_ = v.BindEnv("centipede.honeybee.privateKeyPath", "CENTIPEDE_HONEYBEE_PRIVATE_KEY_PATH")
	_ = v.BindEnv("centipede.beetle.endpoint", "CENTIPEDE_BEETLE_ENDPOINT")
	_ = v.BindEnv("centipede.beetle.username", "CENTIPEDE_BEETLE_USERNAME")
	_ = v.BindEnv("centipede.beetle.password", "CENTIPEDE_BEETLE_PASSWORD")
	_ = v.BindEnv("centipede.tumblebug.endpoint", "CENTIPEDE_TUMBLEBUG_ENDPOINT")
	_ = v.BindEnv("centipede.tumblebug.username", "CENTIPEDE_TUMBLEBUG_USERNAME")
	_ = v.BindEnv("centipede.tumblebug.password", "CENTIPEDE_TUMBLEBUG_PASSWORD")
	_ = v.BindEnv("centipede.api.allow.origins", "CENTIPEDE_API_ALLOW_ORIGINS")
	_ = v.BindEnv("centipede.api.auth.enabled", "CENTIPEDE_API_AUTH_ENABLED")
	_ = v.BindEnv("centipede.api.auth.mode", "CENTIPEDE_API_AUTH_MODE")
	_ = v.BindEnv("centipede.api.username", "CENTIPEDE_API_USERNAME")
	_ = v.BindEnv("centipede.api.password", "CENTIPEDE_API_PASSWORD")
	_ = v.BindEnv("centipede.api.rateLimit", "CENTIPEDE_API_RATE_LIMIT")
	_ = v.BindEnv("centipede.db.type", "CENTIPEDE_DB_TYPE")
	_ = v.BindEnv("centipede.db.sqlite.path", "CENTIPEDE_DB_SQLITE_PATH")
	_ = v.BindEnv("centipede.db.postgres.endpoint", "CENTIPEDE_DB_POSTGRES_ENDPOINT")
	_ = v.BindEnv("centipede.db.postgres.database", "CENTIPEDE_DB_POSTGRES_DATABASE")
	_ = v.BindEnv("centipede.db.postgres.user", "CENTIPEDE_DB_POSTGRES_USER")
	_ = v.BindEnv("centipede.db.postgres.password", "CENTIPEDE_DB_POSTGRES_PASSWORD")
	_ = v.BindEnv("centipede.db.postgres.sslmode", "CENTIPEDE_DB_POSTGRES_SSLMODE")
	_ = v.BindEnv("centipede.migration.stagingDir", "CENTIPEDE_MIGRATION_STAGING_DIR")
	_ = v.BindEnv("centipede.migration.concurrency", "CENTIPEDE_MIGRATION_CONCURRENCY")
	_ = v.BindEnv("centipede.encryption.secretKey", "CENTIPEDE_ENCRYPTION_SECRET_KEY")
	_ = v.BindEnv("centipede.logfile.path", "CENTIPEDE_LOGFILE_PATH")
	_ = v.BindEnv("centipede.logfile.maxsize", "CENTIPEDE_LOGFILE_MAXSIZE")
	_ = v.BindEnv("centipede.logfile.maxbackups", "CENTIPEDE_LOGFILE_MAXBACKUPS")
	_ = v.BindEnv("centipede.logfile.maxage", "CENTIPEDE_LOGFILE_MAXAGE")
	_ = v.BindEnv("centipede.loglevel", "CENTIPEDE_LOGLEVEL")
	_ = v.BindEnv("centipede.logwriter", "CENTIPEDE_LOGWRITER")
	_ = v.BindEnv("centipede.node.env", "CENTIPEDE_NODE_ENV")

	if err := v.ReadInConfig(); err != nil {
		// Config file is optional; environment variables and defaults still apply.
		if _, ok := err.(viper.ConfigFileNotFoundError); !ok {
			panic("failed to read config file: " + err.Error())
		}
	}

	// AutomaticEnv and BindEnv are only consulted by v.Get, while UnmarshalKey
	// decodes the raw config tree — so without this loop every environment
	// override above would be silently ignored. Reading each key through Get and
	// writing it back materialises the resolved value (env first, YAML second)
	// into the override layer that UnmarshalKey does read.
	for _, key := range v.AllKeys() {
		v.Set(key, v.Get(key))
	}

	if err := v.UnmarshalKey("centipede", &Conf); err != nil {
		panic("failed to unmarshal config: " + err.Error())
	}

	// Resolved once here, so a relative path means the same directory however
	// long the server runs, and the value a migration logs is the one it used.
	if dir := strings.TrimSpace(Conf.Migration.StagingDir); dir != "" {
		dir = ExpandTilde(dir)
		if abs, err := filepath.Abs(dir); err == nil {
			dir = abs
		}
		Conf.Migration.StagingDir = dir
	}

	// Settled once here so the db and dao packages can compare it directly.
	// An unknown value is left as is for Validate to report.
	Conf.DB.Type = strings.ToLower(strings.TrimSpace(Conf.DB.Type))
	if Conf.DB.Type == "" {
		Conf.DB.Type = DBTypePostgres
	}
}

// placeholder is the value shipped in conf/cm-centipede.yaml for every
// credential the operator must choose. Compared case-insensitively, and
// rejected whether or not the setting is in use: an unused API credential
// is left empty, never left as the placeholder.
const placeholder = "changeme"

// Validate refuses a configuration that still carries the shipped placeholder
// credentials, naming every offending key and the variable that overrides it.
// It also refuses an unknown centipede.db.type and, for postgres, a missing
// connection setting. Every problem found is reported in one error.
func Validate() error {
	type check struct {
		key, env, value string
	}
	checks := []check{
		{"centipede.beetle.username", "CENTIPEDE_BEETLE_USERNAME", Conf.Beetle.Username},
		{"centipede.beetle.password", "CENTIPEDE_BEETLE_PASSWORD", Conf.Beetle.Password},
		{"centipede.tumblebug.username", "CENTIPEDE_TUMBLEBUG_USERNAME", Conf.Tumblebug.Username},
		{"centipede.tumblebug.password", "CENTIPEDE_TUMBLEBUG_PASSWORD", Conf.Tumblebug.Password},
		{"centipede.api.username", "CENTIPEDE_API_USERNAME", Conf.API.Username},
		{"centipede.api.password", "CENTIPEDE_API_PASSWORD", Conf.API.Password},
		{"centipede.encryption.secretKey", "CENTIPEDE_ENCRYPTION_SECRET_KEY", Conf.Encryption.SecretKey},
	}

	var problems []string

	var missing []string
	switch Conf.DB.Type {
	case DBTypeSQLite:
	case DBTypePostgres:
		// The postgres password is a placeholder only while postgres is in use.
		checks = append(checks, check{"centipede.db.postgres.password", "CENTIPEDE_DB_POSTGRES_PASSWORD", Conf.DB.Postgres.Password})
		for _, c := range []check{
			{"centipede.db.postgres.endpoint", "CENTIPEDE_DB_POSTGRES_ENDPOINT", Conf.DB.Postgres.Endpoint},
			{"centipede.db.postgres.database", "CENTIPEDE_DB_POSTGRES_DATABASE", Conf.DB.Postgres.Database},
			{"centipede.db.postgres.user", "CENTIPEDE_DB_POSTGRES_USER", Conf.DB.Postgres.User},
		} {
			if strings.TrimSpace(c.value) == "" {
				missing = append(missing, fmt.Sprintf("  %s (or %s)", c.key, c.env))
			}
		}
	default:
		problems = append(problems, fmt.Sprintf(
			"centipede.db.type (or CENTIPEDE_DB_TYPE) is %q; it must be %q or %q",
			Conf.DB.Type, DBTypePostgres, DBTypeSQLite))
	}

	// The limiter allows this many requests per second per client, so zero
	// would refuse every request rather than lift the limit.
	if Conf.API.RateLimit <= 0 {
		problems = append(problems, fmt.Sprintf(
			"centipede.api.rateLimit (or CENTIPEDE_API_RATE_LIMIT) must be a positive "+
				"number of requests per second per client (got %d)", Conf.API.RateLimit))
	}

	var bad []string
	for _, c := range checks {
		if strings.ToLower(strings.TrimSpace(c.value)) == placeholder {
			bad = append(bad, fmt.Sprintf("  %s (or %s)", c.key, c.env))
		}
	}
	if len(bad) > 0 {
		problems = append(problems, fmt.Sprintf(
			"the following settings still hold the placeholder %q — "+
				"cm-centipede will not start until they are changed in "+
				"conf/cm-centipede.yaml or overridden by environment variable:\n%s",
			"ChangeMe", strings.Join(bad, "\n")))
	}
	if len(missing) > 0 {
		problems = append(problems, fmt.Sprintf(
			"the following settings are required when centipede.db.type is %q:\n%s",
			DBTypePostgres, strings.Join(missing, "\n")))
	}

	if len(problems) == 0 {
		return nil
	}
	return errors.New(strings.Join(problems, "\n"))
}
