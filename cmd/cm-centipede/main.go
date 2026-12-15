// Package main is the entry point for the cm-centipede server.
//
//	@title			cm-centipede API
//	@description	Cloud-Barista cm-centipede — Multi-cloud filesystem, object storage, and DBMS data migration subsystem.
//	@version		1.0.0
//	@contact.name	Cloud-Barista Community
//	@contact.url	https://github.com/cloud-barista/cm-centipede
//	@host			localhost:8085
//	@BasePath		/
//	@securityDefinitions.basic	BasicAuth
package main

import (
	_ "github.com/cloud-barista/cm-centipede/pkg/api/rest/docs"

	"github.com/cloud-barista/cm-centipede/pkg/api/rest"
	"github.com/cloud-barista/cm-centipede/pkg/api/rest/controller"
	"github.com/cloud-barista/cm-centipede/pkg/config"
	"github.com/cloud-barista/cm-centipede/pkg/core/migration"
	"github.com/cloud-barista/cm-centipede/pkg/cryptoutil"
	"github.com/cloud-barista/cm-centipede/pkg/dao"
	"github.com/cloud-barista/cm-centipede/pkg/db"
	"github.com/cloud-barista/cm-centipede/pkg/logger"
	"github.com/cloud-barista/cm-centipede/pkg/rsautil"
	"github.com/rs/zerolog/log"
)

func main() {
	// 1. Config
	config.Init()

	// 2. Logger
	logger.Init()

	// 3. Refuse the shipped placeholder credentials and an unusable db setting
	if err := config.Validate(); err != nil {
		log.Fatal().Err(err).Msg("invalid configuration")
	}

	// 3a. Configured staging root, when one is set: a directory that cannot be
	// written would otherwise fail every migration that stages.
	if dir := config.Conf.Migration.StagingDir; dir != "" {
		if err := migration.CheckStagingDir(dir); err != nil {
			log.Fatal().Err(err).Msg("unusable centipede.migration.stagingDir")
		}
	}
	// 3b. Configured concurrency: out of range, every migration that relies on
	// it would be refused one by one instead.
	if err := migration.CheckConcurrency(config.Conf.Migration.Concurrency); err != nil {
		log.Fatal().Err(err).Msg("invalid centipede.migration.concurrency")
	}

	// 4. Database
	if err := db.Open(); err != nil {
		log.Fatal().Err(err).Msg("failed to open database")
	}

	// 5. RSA key (honeybee response decryption)
	if err := rsautil.InitRSAKey(); err != nil {
		log.Fatal().Err(err).Msg("failed to initialise RSA key")
	}

	// 6. Encryption salt (per-deployment, stored alongside the data it protects)
	salt, err := db.EncryptionSalt()
	if err != nil {
		log.Fatal().Err(err).Msg("failed to load the encryption salt")
	}

	// 7. AES key (connection credential encryption, see pkg/connsec)
	if err := cryptoutil.InitKey(salt); err != nil {
		log.Fatal().Err(err).Msg("failed to initialise the AES key")
	}

	// 8. Key canary — refuse to run against a database encrypted with another
	// key, rather than failing once per migration later on.
	if err := db.VerifyEncryptionCanary(); err != nil {
		log.Fatal().Err(err).Msg("encryption key mismatch")
	}

	// 9. Validations a restart cut short — none can still be running
	if n, err := dao.FailInterruptedValidations(); err != nil {
		log.Error().Err(err).Msg("failed to close out interrupted validations")
	} else if n > 0 {
		log.Warn().Int64("count", n).Msg("marked validations interrupted by restart as failed")
	}

	// 10. Mark ready and start HTTP server (blocks until SIGINT/SIGTERM)
	controller.IsReady = true
	rest.Start()

	// 11. Cleanup after graceful shutdown
	db.Close()
}
