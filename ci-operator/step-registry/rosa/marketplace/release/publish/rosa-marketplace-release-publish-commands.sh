#!/bin/bash

set +x
set -euo pipefail

readonly SHARED_DIR="${SHARED_DIR:-/tmp}"
readonly MARKETPLACE_ENVIRONMENT="${MARKETPLACE_ENVIRONMENT:-staging}"
readonly MARKETPLACE_DRY_RUN="${MARKETPLACE_DRY_RUN:-true}"
readonly MARKETPLACE_RHCOS_VERSION="${MARKETPLACE_RHCOS_VERSION:-}"
readonly MARKETPLACE_EXPECTED_OCP_VERSION="${MARKETPLACE_EXPECTED_OCP_VERSION:-}"
readonly MARKETPLACE_EXPECTED_AMI_ID="${MARKETPLACE_EXPECTED_AMI_ID:-}"
readonly MARKETPLACE_REHEARSAL_OCP_VERSION="${MARKETPLACE_REHEARSAL_OCP_VERSION:-}"
readonly CREDENTIALS_DIR="${MARKETPLACE_AWS_CREDENTIALS_DIR:-/etc/rosa-marketplace-stage}"
readonly GENERATOR_BIN="${MARKETPLACE_GENERATOR_BIN:-./build/marketplace-release-generator}"
readonly STATE_FILE="${SHARED_DIR}/rosa-marketplace-release-state"
readonly OCP_VERSION_FILE="${SHARED_DIR}/rosa-marketplace-ocp-version"
readonly SELECTED_AMI_FILE="${SHARED_DIR}/rosa-marketplace-selected-ami"
readonly PRODUCT_VERSION_FILE="${SHARED_DIR}/rosa-marketplace-product-version"
readonly CHANGESET_RESULT_FILE="${SHARED_DIR}/rosa-marketplace-changeset-result"

TEMP_CREDENTIALS_FILE=""
TEMP_VERIFIER_DIR=""

cleanup() {
  if [[ -n "${TEMP_CREDENTIALS_FILE}" ]]; then
    rm -f -- "${TEMP_CREDENTIALS_FILE}"
  fi
  if [[ -n "${TEMP_VERIFIER_DIR}" ]]; then
    rm -rf -- "${TEMP_VERIFIER_DIR}"
  fi
  rm -f -- "${SELECTED_AMI_FILE}" "${PRODUCT_VERSION_FILE}" "${CHANGESET_RESULT_FILE}"
}
trap cleanup EXIT

log() {
  printf '[rosa-marketplace-release-publish] %s\n' "$*"
}

fail() {
  log "ERROR: $*" >&2
  exit 1
}

read_required_value() {
  local path="$1"
  local value

  [[ -s "${path}" ]] || fail "required detector output is missing or empty"
  value=$(<"${path}")
  [[ "${value}" != *$'\n'* ]] || fail "detector output must contain one line"
  printf '%s' "${value}"
}

prepare_credentials() {
  local field

  for field in aws_access_key_id aws_secret_access_key; do
    [[ -s "${CREDENTIALS_DIR}/${field}" ]] || fail "staging AWS credentials are missing"
  done

  umask 077
  TEMP_CREDENTIALS_FILE=$(mktemp)
  {
    printf '[stage-release]\n'
    printf 'aws_access_key_id=%s\n' "$(<"${CREDENTIALS_DIR}/aws_access_key_id")"
    printf 'aws_secret_access_key=%s\n' "$(<"${CREDENTIALS_DIR}/aws_secret_access_key")"
  } > "${TEMP_CREDENTIALS_FILE}"

  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE
  export AWS_SHARED_CREDENTIALS_FILE="${TEMP_CREDENTIALS_FILE}"
  export AWS_CONFIG_FILE=/dev/null
  export AWS_EC2_METADATA_DISABLED=true
}

filter_generator_output() {
  local line

  while IFS= read -r line; do
    if [[ "${line}" =~ AWS\ AMI:\ (ami-[a-f0-9]{8,17}) ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}" > "${SELECTED_AMI_FILE}"
      log "Selected AMI: ${BASH_REMATCH[1]}"
    elif [[ "${line}" =~ AWS\ AMI\ RHCOS\ Version:\ ([A-Za-z0-9._-]+) ]]; then
      log "Selected RHCOS version: ${BASH_REMATCH[1]}"
    elif [[ "${line}" =~ Marketplace\ Product\ Version:\ ([0-9]+\.[0-9]+-[0-9]{14}) ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}" > "${PRODUCT_VERSION_FILE}"
      log "Marketplace product version: ${BASH_REMATCH[1]}"
    elif [[ "${line}" == *"changeset has been successfully applied"* ]]; then
      printf 'succeeded\n' > "${CHANGESET_RESULT_FILE}"
      log "Marketplace change set succeeded"
    fi
  done
}

run_generator() {
  rm -f -- "${SELECTED_AMI_FILE}" "${PRODUCT_VERSION_FILE}" "${CHANGESET_RESULT_FILE}"
  if ! "${GENERATOR_BIN}" "$@" 2>&1 | filter_generator_output; then
    fail "Marketplace generator failed; raw output was withheld to protect credentials"
  fi
}

build_verifier() {
  TEMP_VERIFIER_DIR=$(mktemp -d)
  cat > "${TEMP_VERIFIER_DIR}/verify.go" <<'GO'
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"regexp"
	"strings"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/ec2"
	ec2types "github.com/aws/aws-sdk-go-v2/service/ec2/types"
	"github.com/aws/aws-sdk-go-v2/service/marketplacecatalog"
	"github.com/aws/aws-sdk-go-v2/service/sts"
	product "github.com/openshift-online/rosa-marketplace-release-generator/pkg/aws"
	"github.com/openshift-online/rosa-marketplace-release-generator/pkg/aws/marketplace"
)

func stop(message string) {
	fmt.Fprintln(os.Stderr, message)
	os.Exit(1)
}

func details(ctx context.Context, cfg aws.Config) (product.ProductDetails, error) {
	result, err := marketplacecatalog.NewFromConfig(cfg).DescribeEntity(ctx, &marketplacecatalog.DescribeEntityInput{
		Catalog:  aws.String("AWSMarketplace"),
		EntityId: aws.String(marketplace.StagingProductCode),
	})
	if err != nil || result.Details == nil {
		return product.ProductDetails{}, fmt.Errorf("product lookup failed")
	}
	var parsed product.ProductDetails
	if err := json.Unmarshal([]byte(*result.Details), &parsed); err != nil {
		return product.ProductDetails{}, fmt.Errorf("product response invalid")
	}
	return parsed, nil
}

func streamOrAMIExists(current product.ProductDetails, ocp, expectedAMI string) bool {
	for _, version := range current.Versions {
		if version.VersionTitle == ocp || strings.HasPrefix(version.VersionTitle, ocp+"-") {
			return true
		}
		for _, source := range version.Sources {
			if source.Type == "AmazonMachineImage" && source.Image == expectedAMI {
				return true
			}
		}
	}
	return false
}

func hasVersionAMI(current product.ProductDetails, versionTitle, expectedAMI string) bool {
	for _, version := range current.Versions {
		if version.VersionTitle != versionTitle {
			continue
		}
		for _, source := range version.Sources {
			if source.Type == "AmazonMachineImage" && source.Image == expectedAMI {
				return true
			}
		}
	}
	return false
}

func uniqueApprovedAMI(images []ec2types.Image, rhcos, expectedAMI string) bool {
	pattern, err := regexp.Compile("rhcos-" + regexp.QuoteMeta(rhcos))
	if err != nil {
		return false
	}
	matches := 0
	for _, image := range images {
		if image.Name != nil && image.ImageId != nil && pattern.MatchString(*image.Name) {
			matches++
			if *image.ImageId != expectedAMI {
				return false
			}
		}
	}
	return matches == 1
}

func preflight(ctx context.Context, cfg aws.Config, ocp, rhcos, expectedAMI string) {
	identity, err := sts.NewFromConfig(cfg).GetCallerIdentity(ctx, &sts.GetCallerIdentityInput{})
	if err != nil || aws.ToString(identity.Account) != marketplace.StagingAWSAccountID {
		stop("staging account preflight failed")
	}

	images, err := ec2.NewFromConfig(cfg).DescribeImages(ctx, &ec2.DescribeImagesInput{
		Owners: []string{"self"},
	})
	if err != nil {
		stop("AMI preflight query failed")
	}
	if !uniqueApprovedAMI(images.Images, rhcos, expectedAMI) {
		stop("RHCOS version must select exactly the approved AMI")
	}

	current, err := details(ctx, cfg)
	if err != nil {
		stop("Marketplace product preflight failed")
	}
	if streamOrAMIExists(current, ocp, expectedAMI) {
		stop("OCP stream or approved AMI already exists in Marketplace product")
	}
	fmt.Println("Exact staging AMI and vacant product stream verified")
}

func postflight(ctx context.Context, cfg aws.Config, versionTitle, expectedAMI string) {
	ticker := time.NewTicker(30 * time.Second)
	defer ticker.Stop()
	for {
		current, err := details(ctx, cfg)
		if err == nil && hasVersionAMI(current, versionTitle, expectedAMI) {
			fmt.Println("Marketplace product readback verified")
			return
		}
		select {
		case <-ctx.Done():
			stop("Marketplace product readback timed out")
		case <-ticker.C:
		}
	}
}

func main() {
	if len(os.Args) < 2 {
		stop("verification mode missing")
	}
	timeout := 2 * time.Minute
	if os.Args[1] == "postflight" {
		timeout = 10 * time.Minute
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cfg, err := config.LoadDefaultConfig(ctx,
		config.WithRegion(marketplace.MarketplaceRegion),
		config.WithSharedConfigProfile("stage-release"),
	)
	if err != nil {
		stop("staging SDK configuration failed")
	}
	switch os.Args[1] {
	case "preflight":
		if len(os.Args) != 5 {
			stop("preflight arguments invalid")
		}
		preflight(ctx, cfg, os.Args[2], os.Args[3], os.Args[4])
	case "postflight":
		if len(os.Args) != 4 {
			stop("postflight arguments invalid")
		}
		postflight(ctx, cfg, os.Args[2], os.Args[3])
	default:
		stop("verification mode invalid")
	}
}
GO
  if ! GOPROXY=off GOCACHE="${TEMP_VERIFIER_DIR}/go-cache" \
      go build -o "${TEMP_VERIFIER_DIR}/verify" "${TEMP_VERIFIER_DIR}/verify.go" \
      > "${TEMP_VERIFIER_DIR}/build.log" 2>&1; then
    fail "Marketplace verifier build failed"
  fi
}

run_verifier() {
  if ! "${TEMP_VERIFIER_DIR}/verify" "$@"; then
    fail "Marketplace ${1} verification failed"
  fi
}

main() {
  local state
  local ocp_version
  local product_version
  local -a generator_args

  [[ "${MARKETPLACE_ENVIRONMENT}" == "staging" ]] || fail "only staging Marketplace is allowed"
  [[ "${MARKETPLACE_DRY_RUN}" == "true" || "${MARKETPLACE_DRY_RUN}" == "false" ]] \
    || fail "MARKETPLACE_DRY_RUN must be true or false"

  if [[ -n "${MARKETPLACE_REHEARSAL_OCP_VERSION}" ]]; then
    [[ "${MARKETPLACE_DRY_RUN}" == "true" ]] \
      || fail "detector bypass is allowed only for a read-only rehearsal"
    [[ "${MARKETPLACE_REHEARSAL_OCP_VERSION}" == "${MARKETPLACE_EXPECTED_OCP_VERSION}" ]] \
      || fail "rehearsal version does not match the expected version"
    ocp_version="${MARKETPLACE_REHEARSAL_OCP_VERSION}"
    log "Read-only staging rehearsal for pinned OCP ${ocp_version} without detector"
  else
    state=$(read_required_value "${STATE_FILE}")
    case "${state}" in
      wait:*)
        log "No action: detector state is ${state}"
        return 0
        ;;
      ready)
        ;;
      *)
        fail "unexpected detector state"
        ;;
    esac
    ocp_version=$(read_required_value "${OCP_VERSION_FILE}")
  fi
  [[ "${ocp_version}" =~ ^[0-9]+\.[0-9]+$ ]] || fail "detector OCP version is invalid"
  if [[ -n "${MARKETPLACE_EXPECTED_OCP_VERSION}" ]]; then
    [[ "${MARKETPLACE_EXPECTED_OCP_VERSION}" == "${ocp_version}" ]] \
      || fail "detected version does not match the expected version"
  fi
  [[ -x "${GENERATOR_BIN}" ]] || fail "Marketplace release generator is unavailable"
  [[ -n "${MARKETPLACE_RHCOS_VERSION}" ]] \
    || fail "a pinned RHCOS version is required to rehearse or publish a detected release"
  [[ "${MARKETPLACE_RHCOS_VERSION}" =~ ^[A-Za-z0-9._-]+$ ]] \
    || fail "RHCOS version contains unsupported characters"

  generator_args=(release --environment staging --ocp-version "${ocp_version}"
    --aws-profile stage-release --copy-if-duplicate=false
    --rhcos-version "${MARKETPLACE_RHCOS_VERSION}")

  if [[ "${MARKETPLACE_DRY_RUN}" == "true" ]]; then
    log "Checking the staging release candidate with the generator"
  else
    [[ "${MARKETPLACE_EXPECTED_OCP_VERSION}" == "${ocp_version}" ]] \
      || fail "detected version does not match the approved version"
    [[ "${MARKETPLACE_EXPECTED_AMI_ID}" =~ ^ami-[a-f0-9]{8,17}$ ]] \
      || fail "live publication requires an approved AMI ID"
    build_verifier
  fi

  prepare_credentials
  if [[ "${MARKETPLACE_DRY_RUN}" == "true" ]]; then
    run_generator "${generator_args[@]}" --dry-run
    if [[ -n "${MARKETPLACE_EXPECTED_AMI_ID}" ]]; then
      [[ "${MARKETPLACE_EXPECTED_AMI_ID}" =~ ^ami-[a-f0-9]{8,17}$ ]] \
        || fail "read-only preflight requires a valid expected AMI ID"
      [[ "$(read_required_value "${SELECTED_AMI_FILE}")" == "${MARKETPLACE_EXPECTED_AMI_ID}" ]] \
        || fail "generator dry-run selected a different AMI"
      build_verifier
      run_verifier preflight "${ocp_version}" "${MARKETPLACE_RHCOS_VERSION}" "${MARKETPLACE_EXPECTED_AMI_ID}"
    fi
    log "Generator rehearsal completed without Marketplace writes"
  else
    run_generator "${generator_args[@]}" --dry-run
    [[ "$(read_required_value "${SELECTED_AMI_FILE}")" == "${MARKETPLACE_EXPECTED_AMI_ID}" ]] \
      || fail "generator dry-run selected a different AMI"
    run_verifier preflight "${ocp_version}" "${MARKETPLACE_RHCOS_VERSION}" "${MARKETPLACE_EXPECTED_AMI_ID}"
    log "Starting the approved staging publication for OCP ${ocp_version}"
    run_generator "${generator_args[@]}"
    [[ "$(read_required_value "${SELECTED_AMI_FILE}")" == "${MARKETPLACE_EXPECTED_AMI_ID}" ]] \
      || fail "live generator selected a different AMI"
    [[ "$(read_required_value "${CHANGESET_RESULT_FILE}")" == "succeeded" ]] \
      || fail "Marketplace change set did not report success"
    product_version=$(read_required_value "${PRODUCT_VERSION_FILE}")
    [[ "${product_version}" == "${ocp_version}-"* ]] \
      || fail "Marketplace product version does not match approved OCP version"
    run_verifier postflight "${product_version}" "${MARKETPLACE_EXPECTED_AMI_ID}"
  fi
}

main "$@"
