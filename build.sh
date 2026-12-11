#!/bin/bash

source /opt/buildpiper/shell-functions/functions.sh
source /opt/buildpiper/shell-functions/log-functions.sh
source /opt/buildpiper/shell-functions/str-functions.sh
source /opt/buildpiper/shell-functions/file-functions.sh
source /opt/buildpiper/shell-functions/aws-functions.sh


if [ "$DEBUG" = true ]; then
  set -x
fi

# ---------------------------------------------------------------------------
# Logging helpers (display only; no effect on the deployment logic)
# ---------------------------------------------------------------------------
logSection() {
    logInfoMessage "=========================================="
    logInfoMessage "$1"
    logInfoMessage "=========================================="
}

logHint() {
    logInfoMessage "  [Hint] $1"
}

# Pause "set -x" (DEBUG=true) while secrets are handled, so values never reach the log
xtraceOff() {
    if [[ $- == *x* ]]; then XTRACE_RESTORE=true; else XTRACE_RESTORE=false; fi
    { set +x; } 2>/dev/null
}

xtraceRestore() {
    if [ "${XTRACE_RESTORE:-false}" = true ]; then set -x; fi
}

DEPLOYED_SERVICES=()
UPDATED_RULES=()
# Saved at start: the ECS loop below reuses $SERVICE as its loop variable
SUMMARY_SERVICE_FLAG="${SERVICE:-false}"
SUMMARY_SCHEDULER_FLAG="${SCHEDULER:-false}"

logDeploymentSummary() {
    local result="$1"
    logSection "Deployment summary"
    logInfoMessage "Result                 : ${result}"
    logInfoMessage "ECS cluster            : ${ECS_CLUSTER:-<not set>}"
    if [[ "${SUMMARY_SERVICE_FLAG}" == "true" ]]; then
        logInfoMessage "ECS services deployed  : ${#DEPLOYED_SERVICES[@]} ${DEPLOYED_SERVICES[*]:+(${DEPLOYED_SERVICES[*]})}"
    else
        logInfoMessage "ECS services deployed  : skipped (SERVICE is not 'true')"
    fi
    if [[ "${SUMMARY_SCHEDULER_FLAG}" == "true" ]]; then
        logInfoMessage "Scheduler rules updated: ${#UPDATED_RULES[@]} ${UPDATED_RULES[*]:+(${UPDATED_RULES[*]})}"
    else
        logInfoMessage "Scheduler rules updated: skipped (SCHEDULER is not 'true')"
    fi
    if [ -f deployment.env ];      then logInfoMessage "deployment.env         : $(cat deployment.env)"; fi
    if [ -f cron-deployment.env ]; then logInfoMessage "cron-deployment.env    : $(cat cron-deployment.env)"; fi
    if [ -f mutation.env ];        then logInfoMessage "mutation.env           : $(cat mutation.env)"; fi
    logInfoMessage "Total time             : ${SECONDS}s"
    logInfoMessage "=========================================="
}

CODEBASE_LOCATION="${WORKSPACE}"/"${CODEBASE_DIR}"

logInfoMessage "I'll do processing at [$CODEBASE_LOCATION]"

sleep "$SLEEP_DURATION"

cd "${CODEBASE_LOCATION}" || logErrorMessage "Cannot open codebase location: ${CODEBASE_LOCATION}. Check WORKSPACE and CODEBASE_DIR."

TASK_STATUS=0

DEPLOY_ENV_FILE="./deploy.env"

if [ "${ASSUME_ROLE:-false}" == "true" ]; then
    AWS_AUTH_MODE="Assume IAM role ${ROLE_NAME:-<ROLE_NAME not set>} in account ${ACCOUNT_ID:-<ACCOUNT_ID not set>}"
elif [ -n "${AWS_PROFILE:-}" ]; then
    AWS_AUTH_MODE="AWS profile '${AWS_PROFILE}'"
else
    AWS_AUTH_MODE="Runner's default AWS credentials"
fi

logSection "ECS deployment step"
logInfoMessage "Codebase location      : ${CODEBASE_LOCATION}"
logInfoMessage "Deploy env file        : ${DEPLOY_ENV_FILE}"
logInfoMessage "AWS authentication     : ${AWS_AUTH_MODE}"
logInfoMessage "Deploy ECS services    : ${SERVICE:-false}"
logInfoMessage "Deploy scheduler rules : ${SCHEDULER:-false}"
logInfoMessage "Wait for stability     : ${WAIT:-false}"
logInfoMessage "Mark mutation          : ${MUTATION:-false}"
logInfoMessage "Debug (set -x)         : ${DEBUG:-false}"



setupAwsCredentials() {

    logInfoMessage "=== Setting up AWS credentials ==="

    add_event "AWS_CREDENTIAL_SETUP" "Started" "AWS_CREDENTIAL_SETUP_STARTED" "Starting AWS credentials setup"

    if [ "${ASSUME_ROLE:-false}" == "true" ]; then

        add_event "AWS_CREDENTIAL_SETUP" "Started" "AWS_ROLE_ASSUMPTION_STARTED" "Starting AWS IAM role assumption"

        if [ -z "${ACCOUNT_ID:-}" ] || [ -z "${ROLE_NAME:-}" ]; then

            logErrorMessage "ACCOUNT_ID and ROLE_NAME must be set when ASSUME_ROLE=true (ACCOUNT_ID='${ACCOUNT_ID:-}', ROLE_NAME='${ROLE_NAME:-}')"
            logHint "Set both ACCOUNT_ID and ROLE_NAME, or set ASSUME_ROLE=false and use AWS_PROFILE instead."
            add_event "AWS_CREDENTIAL_SETUP" "Failed" "AWS_ROLE_CONFIGURATION_INVALID" "ACCOUNT_ID and ROLE_NAME must be set when ASSUME_ROLE=true"
            exit 1
        fi

        ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/${ROLE_NAME}"

        logInfoMessage "Assuming AWS IAM role: ${ROLE_ARN}"

        xtraceOff
        if ! getAssumeRole "$ROLE_ARN"; then

            xtraceRestore
            logErrorMessage "Failed to assume AWS IAM role: ${ROLE_ARN}"
            logHint "Check that the runner's AWS identity is allowed sts:AssumeRole on this role, and that the role's trust policy allows that identity."
            add_event "AWS_CREDENTIAL_SETUP" "Failed" "AWS_ROLE_ASSUMPTION_FAILED" "Failed to assume AWS IAM role"
            exit 1
        fi

        xtraceRestore
        logInfoMessage "AWS IAM role assumed successfully: ${ROLE_ARN}"
        add_event "AWS_CREDENTIAL_SETUP" "Successful" "AWS_ROLE_ASSUMPTION_SUCCESS" "AWS IAM role assumed successfully"

    else

        logInfoMessage "ASSUME_ROLE is not set to 'true', using AWS profile"

        add_event "AWS_CREDENTIAL_SETUP" "Started" "AWS_PROFILE_AUTHENTICATION_STARTED" "Starting AWS profile based authentication"

        if [ -z "${AWS_PROFILE:-}" ]; then

            logErrorMessage "AWS_PROFILE must be set when ASSUME_ROLE=false"
            logHint "Set AWS_PROFILE to a profile in ~/.aws/config, or set ASSUME_ROLE=true with ACCOUNT_ID and ROLE_NAME."
            add_event "AWS_CREDENTIAL_SETUP" "Failed" "AWS_PROFILE_MISSING" "AWS_PROFILE must be set when ASSUME_ROLE=false"
            exit 1
        fi

        export AWS_PROFILE="${AWS_PROFILE}"

        # Keep the secret values out of the log when DEBUG=true (set -x)
        xtraceOff

        # Get credentials from AWS profile
        export AWS_ACCESS_KEY_ID="$(aws configure get aws_access_key_id --profile "$AWS_PROFILE")"
        export AWS_SECRET_ACCESS_KEY="$(aws configure get aws_secret_access_key --profile "$AWS_PROFILE")"
        export AWS_SESSION_TOKEN="$(aws configure get aws_session_token --profile "$AWS_PROFILE" 2>/dev/null || true)"

        # Get region from AWS profile
        export AWS_REGION="$(aws configure get region --profile "$AWS_PROFILE")"
        export AWS_DEFAULT_REGION="$AWS_REGION"

        xtraceRestore
        if [ -n "${AWS_SESSION_TOKEN:-}" ]; then
            logInfoMessage "Profile provides temporary credentials (session token present)"
        fi

        logInfoMessage "AWS credentials loaded from profile: ${AWS_PROFILE}"

        add_event "AWS_CREDENTIAL_SETUP" "Successful" "AWS_PROFILE_CREDENTIALS_LOADED" "AWS credentials loaded successfully from configured AWS profile"

    fi

    if [ -z "${AWS_ACCESS_KEY_ID:-}" ]; then

        logErrorMessage "AWS_ACCESS_KEY_ID is not set"
        logHint "With ASSUME_ROLE=false, add aws_access_key_id to profile '${AWS_PROFILE:-}' in ~/.aws/credentials. With ASSUME_ROLE=true, check that getAssumeRole exported the credentials."
        add_event "AWS_CREDENTIAL_SETUP" "Failed" "AWS_ACCESS_KEY_ID_MISSING" "AWS_ACCESS_KEY_ID is not set"
        exit 1
    fi

    xtraceOff
    if [ -z "${AWS_SECRET_ACCESS_KEY:-}" ]; then

        xtraceRestore
        logErrorMessage "AWS_SECRET_ACCESS_KEY is not set"
        logHint "With ASSUME_ROLE=false, add aws_secret_access_key to profile '${AWS_PROFILE:-}' in ~/.aws/credentials. With ASSUME_ROLE=true, check that getAssumeRole exported the credentials."
        add_event "AWS_CREDENTIAL_SETUP" "Failed" "AWS_SECRET_ACCESS_KEY_MISSING" "AWS_SECRET_ACCESS_KEY is not set"
        exit 1
    fi
    xtraceRestore

    if [ -z "${AWS_REGION:-}" ]; then

        logErrorMessage "AWS_REGION is not set"
        logHint "Set 'region' in the AWS profile, or set AWS_REGION for this step."
        add_event "AWS_CREDENTIAL_SETUP" "Failed" "AWS_REGION_MISSING" "AWS_REGION is not set"
        exit 1
    fi

    add_event "AWS_AUTHENTICATION" "Started" "AWS_AUTHENTICATION_STARTED" "Validating AWS authentication using STS"

    if ! AWS_IDENTITY=$(aws sts get-caller-identity 2>/tmp/aws_error.log); then

        logErrorMessage "AWS authentication failed (sts get-caller-identity). AWS error output:"
        cat /tmp/aws_error.log
        logHint "Common causes: expired or wrong keys, a missing session token for temporary credentials, or no network access to AWS STS."
        add_event "AWS_AUTHENTICATION" "Failed" "AWS_AUTHENTICATION_FAILED" "AWS authentication failed during STS get-caller-identity validation"
        exit 1
    fi


    AWS_ACCOUNT_ID=$(echo "$AWS_IDENTITY" | jq -r '.Account')
    AWS_ARN=$(echo "$AWS_IDENTITY" | jq -r '.Arn')

    logInfoMessage "AWS authentication successful"
    logInfoMessage "AWS Account ID: ${AWS_ACCOUNT_ID}"
    logInfoMessage "AWS Region: ${AWS_REGION}"
    logInfoMessage "AWS ARN: ${AWS_ARN}"

    add_event "AWS_AUTHENTICATION" "Successful" "AWS_AUTHENTICATION_SUCCESS" "AWS credentials configured and authentication successful"
    logInfoMessage "=== AWS credentials setup completed ==="
}

if [[ "${ASSUME_ROLE:-false}" == "true" || -n "${AWS_PROFILE:-}" ]]; then

    add_event "AWS_CREDENTIAL_SETUP_FUNCTION" "Started" "AWS_CREDENTIAL_SETUP_FUNCTION_STARTED" "AWS credentials setup function execution started"
    if setupAwsCredentials; then
        add_event "AWS_CREDENTIAL_SETUP_FUNCTION" "Successful" "AWS_CREDENTIAL_SETUP_FUNCTION_COMPLETED" "AWS credentials setup function completed successfully"

    else
        add_event "AWS_CREDENTIAL_SETUP_FUNCTION" "Failed" "AWS_CREDENTIAL_SETUP_FUNCTION_FAILED" "AWS credentials setup function failed"
        exit 1
    fi

else

    logInfoMessage "Neither ASSUME_ROLE=true nor AWS_PROFILE is set, skipping AWS credential setup"
    add_event "AWS_CREDENTIAL_SETUP_FUNCTION" "Skipped" "AWS_CREDENTIAL_SETUP_SKIPPED" "AWS credential setup skipped because neither ASSUME_ROLE=true nor AWS_PROFILE is set"
fi


logSection "Loading deployment environment file"
logInfoMessage "File: ${CODEBASE_LOCATION}/${DEPLOY_ENV_FILE#./}"

add_event "DEPLOY_ENV_VALIDATION" "Started" "DEPLOY_ENV_VALIDATION_STARTED" "Validating deployment environment file: ${DEPLOY_ENV_FILE}"

if [ ! -f "$DEPLOY_ENV_FILE" ]; then

    logErrorMessage "File not found: $DEPLOY_ENV_FILE (in ${CODEBASE_LOCATION})"
    logHint "deploy.env must be in the codebase directory. Check that the step that registers the task definitions ran before this one and wrote it there."
    add_event "DEPLOY_ENV_VALIDATION" "Failed" "DEPLOY_ENV_FILE_NOT_FOUND" "Deployment environment file not found: ${DEPLOY_ENV_FILE}"
    exit 1
fi


xtraceOff
if ! source "$DEPLOY_ENV_FILE"; then

    xtraceRestore
    logErrorMessage "Failed to source deployment environment file: ${DEPLOY_ENV_FILE}"
    logHint "Check the file for shell syntax errors, e.g. values with spaces that are not quoted."
    add_event "DEPLOY_ENV_VALIDATION" "Failed" "DEPLOY_ENV_FILE_SOURCE_FAILED" "Failed to source deployment environment file: ${DEPLOY_ENV_FILE}"
    exit 1
fi
xtraceRestore


# Log variable names only, never values (the file may hold sensitive data)
DEPLOY_ENV_VARS="$(grep -oE '^[[:space:]]*(export[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*=' "$DEPLOY_ENV_FILE" | sed -E 's/^[[:space:]]*(export[[:space:]]+)?//; s/=$//' | tr '\n' ' ')"
logInfoMessage "Loaded ${DEPLOY_ENV_FILE}. Variables: ${DEPLOY_ENV_VARS:-<none>}"
logInfoMessage "ECS cluster            : ${ECS_CLUSTER:-<not set>}"
logInfoMessage "SERVICES               : ${SERVICES:-<not set>}"
logInfoMessage "SCHEDULER_RULES        : ${SCHEDULER_RULES:-<not set>}"
if [[ "${SERVICE:-false}" == "true" && -z "${ECS_CLUSTER:-}" ]]; then
    logWarningMessage "ECS_CLUSTER is not set; 'aws ecs' commands will fail or use the default cluster."
fi

add_event "DEPLOY_ENV_VALIDATION" "Successful" "DEPLOY_ENV_VALIDATED" "Deployment environment file validated and loaded successfully"

markDeploymentMutated() {

  add_event "DEPLOYMENT_MUTATION" "Started" "DEPLOYMENT_MUTATION_STARTED" "Marking deployment as mutated"

  if ! printf '%s\n' "DEPLOY_MUTATED=true" > mutation.env; then

    logErrorMessage "Failed to create mutation.env"
    add_event "DEPLOYMENT_MUTATION" "Failed" "MUTATION_ENV_WRITE_FAILED" "Failed to write DEPLOY_MUTATED=true to mutation.env"
    return 1
  fi


  if ! grep -v '^DEPLOY_MUTATED=' deploy.env > deploy.env.tmp; then
    true
  fi

  if ! printf '%s\n' "DEPLOY_MUTATED=true" >> deploy.env.tmp; then

    logErrorMessage "Failed to update deploy.env"
    rm -f deploy.env.tmp
    add_event "DEPLOYMENT_MUTATION" "Failed" "DEPLOY_ENV_UPDATE_FAILED" "Failed to update deploy.env with DEPLOY_MUTATED=true"
    return 1
  fi


  if ! mv deploy.env.tmp deploy.env; then

    logErrorMessage "Failed to replace deploy.env"
    add_event "DEPLOYMENT_MUTATION" "Failed" "DEPLOY_ENV_REPLACE_FAILED" "Failed to replace deploy.env after marking deployment as mutated"
    return 1
  fi


  logInfoMessage "Marked deployment as mutated in mutation.env and deploy.env"
  add_event "DEPLOYMENT_MUTATION" "Successful" "DEPLOYMENT_MARKED_MUTATED" "Deployment marked as mutated successfully"
  return 0
}

deployecsServices() {

  add_event "ECS_SERVICE_DEPLOYMENT" "Started" "ECS_SERVICE_DEPLOYMENT_STARTED" "ECS service deployment started"

  if [ -z "${SERVICES:-}" ]; then

    logErrorMessage "SERVICES is empty; nothing to deploy"
    logHint "Set SERVICES to a comma-separated list of ECS service names, e.g. SERVICES=api,worker"
    add_event "ECS_SERVICE_DEPLOYMENT" "Failed" "ECS_SERVICES_EMPTY" "SERVICES is empty"
    return 1
  fi


  IFS=',' read -ra SERVICE_LIST <<< "$SERVICES"

  local service_total=${#SERVICE_LIST[@]} service_index=0 wait_start
  logSection "Deploying ${service_total} ECS service(s) to cluster ${ECS_CLUSTER:-<not set>}"

  for SERVICE in "${SERVICE_LIST[@]}"; do

    service_index=$((service_index + 1))

    SERVICE="$(echo "$SERVICE" | xargs)"

    if [ -z "$SERVICE" ]; then

        logErrorMessage "Empty service name found at position ${service_index} in SERVICES='${SERVICES}'"
        logHint "Remove the extra comma from SERVICES."
        add_event "ECS_SERVICE_DEPLOYMENT" "Failed" "ECS_SERVICE_NAME_EMPTY" "Empty service name found in SERVICES"
        return 1
    fi

    SERVICE_UPPER="$(echo "$SERVICE" | tr '[:lower:]-' '[:upper:]_')"

    TASK_DEF_VAR="${SERVICE_UPPER}_TASK_DEF_ARN"

    if [ -z "${!TASK_DEF_VAR:-}" ]; then

        logErrorMessage "${TASK_DEF_VAR} is not set in $DEPLOY_ENV_FILE (needed for service: ${SERVICE})"
        logHint "The variable name is the service name in upper case with '-' replaced by '_', plus _TASK_DEF_ARN."
        add_event "ECS_SERVICE_DEPLOYMENT" "Failed" "TASK_DEFINITION_ARN_MISSING" "${TASK_DEF_VAR} is not set for service: ${SERVICE}"
        return 1
    fi


    TASK_DEF_ARN="${!TASK_DEF_VAR}"
    add_event "ECS_SERVICE_DEPLOYMENT" "Started" "SERVICE_DEPLOYMENT_STARTED" "Deployment started for service: ${SERVICE}"

    logSection "[${service_index}/${service_total}] Deploying ECS service: ${SERVICE}"


    if [ -z "$TASK_DEF_ARN" ]; then

        logErrorMessage "Task definition ARN not found for service: $SERVICE"
        add_event "ECS_SERVICE_DEPLOYMENT" "Failed" "TASK_DEFINITION_ARN_EMPTY" "Task definition ARN not found for service: ${SERVICE}"
        return 1
    fi


    logInfoMessage "Cluster         : ${ECS_CLUSTER}"
    logInfoMessage "Service         : ${SERVICE}"
    logInfoMessage "Task definition : ${TASK_DEF_ARN} (from ${TASK_DEF_VAR})"
    logInfoMessage "Updating service and forcing a new deployment..."

    add_event "ECS_SERVICE_UPDATE" "Started" "ECS_SERVICE_UPDATE_STARTED" "Updating ECS service: ${SERVICE}"

    if ! aws ecs update-service \
        --cluster "${ECS_CLUSTER}" \
        --service "${SERVICE}" \
        --task-definition "${TASK_DEF_ARN}" \
        --force-new-deployment > /dev/null; then

        logErrorMessage "Failed to update ECS service: ${SERVICE} (see the AWS error above)"
        logHint "Check that service '${SERVICE}' exists in cluster '${ECS_CLUSTER}', the task definition ARN is valid, and the identity has ecs:UpdateService and iam:PassRole."
        add_event "ECS_SERVICE_UPDATE" "Failed" "ECS_SERVICE_UPDATE_FAILED" "Failed to update ECS service: ${SERVICE}"
        echo "DEPLOYMENT_STATUS=FAILED" > deployment.env
        logInfoMessage "Deployment status as FAILED stored in deployment.env"
        return 1
    fi


    logInfoMessage "Service update accepted; new deployment started: ${SERVICE}"
    add_event "ECS_SERVICE_UPDATE" "Successful" "ECS_SERVICE_UPDATE_SUCCESS" "ECS service updated successfully: ${SERVICE}"

    if [[ "${MUTATION:-false}" == "true" ]]; then

        logInfoMessage "Marking mutation in mutation.env"

        if ! markDeploymentMutated; then
            add_event "DEPLOYMENT_MUTATION" "Failed" "DEPLOYMENT_MUTATION_FAILED" "Failed to mark deployment as mutated for service: ${SERVICE}"
            return 1
        fi

    else

        logWarningMessage "MUTATION is not set to 'true', skipping mutation marking"
        add_event "DEPLOYMENT_MUTATION" "Skipped" "DEPLOYMENT_MUTATION_SKIPPED" "Mutation marking skipped because MUTATION is not true"
    fi

    if [[ "${WAIT:-false}" == "true" ]]; then

        logInfoMessage "Waiting for service stability: ${SERVICE} (the AWS CLI checks every 15s, up to 10 minutes)"
        wait_start=$SECONDS

        add_event "ECS_SERVICE_STABILITY" "Started" "ECS_SERVICE_STABILITY_WAIT_STARTED" "Waiting for ECS service stability: ${SERVICE}"


        if ! aws ecs wait services-stable \
            --cluster "${ECS_CLUSTER}" \
            --services "${SERVICE}"; then

            logErrorMessage "ECS service failed to become stable: ${SERVICE} (after $((SECONDS - wait_start))s)"

            logInfoMessage "========== ECS SERVICE STATUS =========="

            aws ecs describe-services \
                --cluster "${ECS_CLUSTER}" \
                --services "${SERVICE}" \
                --query 'services[0].{Status:status,Running:runningCount,Desired:desiredCount,Pending:pendingCount,Deployments:deployments[*].{Status:status,Running:runningCount,Desired:desiredCount,TaskDef:taskDefinition}}' \
                --output table

            logInfoMessage "========== ECS SERVICE EVENTS =========="

            aws ecs describe-services \
                --cluster "${ECS_CLUSTER}" \
                --services "${SERVICE}" \
                --query 'services[0].events[0:15].[createdAt,message]' \
                --output table

            logHint "The service events above usually show the cause, e.g. tasks failing health checks, image pull errors, missing secrets or not enough capacity."

            echo "DEPLOYMENT_STATUS=FAILED" > deployment.env
            logInfoMessage "Deployment status as FAILED stored in deployment.env"

            add_event "ECS_SERVICE_STABILITY" "Failed" "ECS_SERVICE_STABILITY_FAILED" "ECS service did not become stable: ${SERVICE}"
            add_event "ECS_SERVICE_DEPLOYMENT" "Failed" "SERVICE_DEPLOYMENT_FAILED" "Deployment failed because ECS service did not become stable: ${SERVICE}"
            return 1
        fi

        logInfoMessage "Service stable: ${SERVICE} (took $((SECONDS - wait_start))s)"
        add_event "ECS_SERVICE_STABILITY" "Successful" "ECS_SERVICE_STABLE" "ECS service became stable successfully: ${SERVICE}"

    else

        logWarningMessage "WAIT is not set to 'true', skipping wait for service stability"
        add_event "ECS_SERVICE_STABILITY" "Skipped" "ECS_SERVICE_STABILITY_WAIT_SKIPPED" "ECS service stability wait skipped because WAIT is not true for service: ${SERVICE}"
    fi


    DEPLOYED_SERVICES+=("${SERVICE}")
    logInfoMessage "[${service_index}/${service_total}] Deployment completed: ${SERVICE}"
    add_event "ECS_SERVICE_DEPLOYMENT" "Successful" "SERVICE_DEPLOYMENT_SUCCESS" "Deployment completed successfully for service: ${SERVICE}"

  done

  echo "DEPLOYMENT_STATUS=SUCCESS" > deployment.env
  logInfoMessage "All ${#DEPLOYED_SERVICES[@]} ECS service(s) deployed. Status SUCCESS stored in deployment.env"

  add_event "ECS_SERVICE_DEPLOYMENT" "Successful" "ECS_SERVICE_DEPLOYMENT_COMPLETED" "All ECS services deployed successfully"
  return 0
}

deploycronServices() {

    add_event "SCHEDULER_DEPLOYMENT" "Started" "SCHEDULER_DEPLOYMENT_STARTED" "EventBridge scheduler deployment started"


    if [ -z "${SCHEDULER_RULES:-}" ]; then

        logErrorMessage "SCHEDULER_RULES is empty; nothing to update"
        logHint "Set SCHEDULER_RULES to a comma-separated list of EventBridge rule names."
        add_event "SCHEDULER_DEPLOYMENT" "Failed" "SCHEDULER_RULES_EMPTY" "SCHEDULER_RULES is empty"
        return 1
    fi


    IFS=',' read -ra SCHEDULER_LIST <<< "${SCHEDULER_RULES}"

    local rule_total=${#SCHEDULER_LIST[@]} rule_index=0 put_targets_output failed_count
    logSection "Updating ${rule_total} EventBridge scheduler rule(s)"

    for RULE in "${SCHEDULER_LIST[@]}"; do

        rule_index=$((rule_index + 1))
        RULE="$(echo "${RULE}" | xargs)"
        if [ -z "${RULE}" ]; then
            logWarningMessage "Skipping empty entry at position ${rule_index} in SCHEDULER_RULES"
            continue
        fi
        SCHEDULER_NAME="${RULE}"
        SCHEDULER_UPPER="$(echo "${SCHEDULER_NAME}" |tr '[:lower:]-' '[:upper:]_')"

        TASK_DEF_VAR="PREVIOUS_${SCHEDULER_UPPER}_TASK_DEF"
        NEW_TASK_DEF_VAR="${SCHEDULER_UPPER}_TASK_DEF_ARN"


        if [ -z "${!NEW_TASK_DEF_VAR:-}" ]; then

            logErrorMessage "${NEW_TASK_DEF_VAR} is not set in $DEPLOY_ENV_FILE (needed for rule: ${RULE})"
            logHint "The variable name is the rule name in upper case with '-' replaced by '_', plus _TASK_DEF_ARN."
            add_event "SCHEDULER_DEPLOYMENT" "Failed" "SCHEDULER_TASK_DEFINITION_MISSING" "${NEW_TASK_DEF_VAR} is not set for scheduler rule: ${RULE}"
            return 1
        fi


        CRON_TASK_DEF_ARN="${!NEW_TASK_DEF_VAR}"

        CURRENT_TARGETS_FILE="current-targets-${RULE}.json"
        CURRENT_TARGETS_ARRAY_FILE="current-targets-array-${RULE}.json"


        if [ ! -f "${CURRENT_TARGETS_FILE}" ]; then
            logErrorMessage "Current targets file ${CURRENT_TARGETS_FILE} missing for rule ${RULE}"
            logHint "Check that the earlier step that saves the rule's current EventBridge targets ran and wrote it to ${CODEBASE_LOCATION}."
            add_event "SCHEDULER_TARGET_VALIDATION" "Failed" "CURRENT_TARGETS_FILE_MISSING" "Current targets file missing for scheduler rule: ${RULE}"
            return 1
        fi


        if [ ! -f "${CURRENT_TARGETS_ARRAY_FILE}" ]; then

            logErrorMessage "Current targets array file ${CURRENT_TARGETS_ARRAY_FILE} missing for rule ${RULE}"
            logHint "Check that the earlier step that saves the rule's current EventBridge targets ran and wrote it to ${CODEBASE_LOCATION}."
            add_event "SCHEDULER_TARGET_VALIDATION" "Failed" "CURRENT_TARGETS_ARRAY_FILE_MISSING" "Current targets array file missing for scheduler rule: ${RULE}"
            return 1
        fi


        add_event "SCHEDULER_TARGET_VALIDATION" "Successful" "SCHEDULER_TARGET_FILES_VALID" "Current scheduler target files validated for rule: ${RULE}"


        logSection "[${rule_index}/${rule_total}] Updating EventBridge rule: ${RULE}"
        logInfoMessage "Rule            : ${RULE}"
        logInfoMessage "Task definition : ${CRON_TASK_DEF_ARN} (from ${NEW_TASK_DEF_VAR})"
        logInfoMessage "Previous task   : ${!TASK_DEF_VAR:-<not recorded>} (from ${TASK_DEF_VAR})"
        logInfoMessage "Current targets : ${CURRENT_TARGETS_FILE}"


        UPDATED_TARGETS_FILE="updated-targets-${RULE}.json"

        add_event "SCHEDULER_TARGET_UPDATE" "Started" "SCHEDULER_TARGET_UPDATE_STARTED" "Preparing updated EventBridge target for rule: ${RULE}"


        if ! jq --arg cron_arn "${CRON_TASK_DEF_ARN}" '
            [
            .Targets[0]
            | {
                Id,
                Arn,
                RoleArn,
                Input,
                InputPath,
                InputTransformer,
                RetryPolicy,
                DeadLetterConfig,
                EcsParameters
              }
            | del(.. | nulls)
            | .EcsParameters.TaskDefinitionArn = $cron_arn
            ]
          ' "${CURRENT_TARGETS_FILE}" > "${UPDATED_TARGETS_FILE}"; then

            logErrorMessage "Failed to generate updated targets file for rule: ${RULE}"
            logHint "Check that ${CURRENT_TARGETS_FILE} is valid JSON with a non-empty Targets array (output of 'aws events list-targets-by-rule')."
            add_event "SCHEDULER_TARGET_UPDATE" "Failed" "UPDATED_TARGET_FILE_GENERATION_FAILED" "Failed to generate updated targets file for rule: ${RULE}"
            return 1
        fi


        add_event "SCHEDULER_TARGET_UPDATE" "Successful" "UPDATED_TARGET_FILE_GENERATED" "Updated EventBridge target file generated for rule: ${RULE}"

        add_event "EVENTBRIDGE_TARGET_UPDATE" "Started" "EVENTBRIDGE_TARGET_UPDATE_STARTED" "Updating EventBridge targets for rule: ${RULE}"


        logInfoMessage "Updated targets written to ${UPDATED_TARGETS_FILE}; applying with put-targets..."

        if ! put_targets_output=$(aws events put-targets \
            --rule "${RULE}" \
            --targets "file://${UPDATED_TARGETS_FILE}" \
            --output json); then

            logErrorMessage "Failed to update EventBridge targets for rule: ${RULE} (see the AWS error above)"
            logHint "Check that rule '${RULE}' exists in this region (${AWS_REGION:-default}) and the identity has events:PutTargets and iam:PassRole for the target role."

            echo "CRON_DEPLOYMENT_STATUS=FAILED" > cron-deployment.env
            logInfoMessage "CRON Deployment status as FAILED stored in cron-deployment.env"

            add_event "EVENTBRIDGE_TARGET_UPDATE" "Failed" "EVENTBRIDGE_TARGET_UPDATE_FAILED" "Failed to update EventBridge targets for rule: ${RULE}"
            add_event "SCHEDULER_DEPLOYMENT" "Failed" "SCHEDULER_RULE_DEPLOYMENT_FAILED" "Scheduler deployment failed for rule: ${RULE}"

            return 1
        fi


        # put-targets can succeed while rejecting single targets; report them
        failed_count="$(echo "${put_targets_output}" | jq -r '.FailedEntryCount // 0' 2>/dev/null)"
        if [[ "${failed_count:-0}" =~ ^[0-9]+$ ]] && (( failed_count > 0 )); then
            logWarningMessage "EventBridge reported ${failed_count} failed target(s) for rule ${RULE}:"
            echo "${put_targets_output}" | jq -r '.FailedEntries[] | "  - Target \(.TargetId): \(.ErrorCode) \(.ErrorMessage)"' 2>/dev/null
        fi

        UPDATED_RULES+=("${RULE}")
        logInfoMessage "[${rule_index}/${rule_total}] EventBridge rule updated: ${RULE}"
        add_event "EVENTBRIDGE_TARGET_UPDATE" "Successful" "EVENTBRIDGE_TARGET_UPDATE_SUCCESS" "EventBridge targets updated successfully for rule: ${RULE}"
        add_event "SCHEDULER_DEPLOYMENT" "Successful" "SCHEDULER_RULE_DEPLOYMENT_SUCCESS" "Scheduler deployment completed successfully for rule: ${RULE}"

    done


    echo "CRON_DEPLOYMENT_STATUS=SUCCESS" > cron-deployment.env
    logInfoMessage "All ${#UPDATED_RULES[@]} scheduler rule(s) updated. Status SUCCESS stored in cron-deployment.env"
    add_event "SCHEDULER_DEPLOYMENT" "Successful" "SCHEDULER_DEPLOYMENT_COMPLETED" "All EventBridge scheduler rules deployed successfully"

    return 0
}


if [[ "${SERVICE:-false}" == "true" || "${SCHEDULER:-false}" == "true" ]]; then

    if [[ "${SERVICE:-false}" == "true" ]]; then

        logInfoMessage "SERVICE is set to 'true', updating services"

        if ! deployecsServices; then

            TASK_STATUS=1
            logDeploymentSummary "FAILED (ECS service deployment)"
            saveTaskStatus ${TASK_STATUS} ${ACTIVITY_SUB_TASK_CODE}
            add_event "DEPLOYMENT_EXECUTION" "Failed" "ECS_SERVICE_DEPLOYMENT_FAILED" "ECS service deployment failed"
            exit 1
        fi

    else

        logInfoMessage "SERVICE is not set to 'true', skipping services"
        add_event "ECS_SERVICE_DEPLOYMENT" "Skipped" "ECS_SERVICE_DEPLOYMENT_SKIPPED" "ECS service deployment skipped because SERVICE is not true"
    fi


    if [[ "${SCHEDULER:-false}" == "true" ]]; then

        logInfoMessage "SCHEDULER is set to 'true', updating scheduler"

        if ! deploycronServices; then

            TASK_STATUS=1
            logDeploymentSummary "FAILED (scheduler deployment)"
            saveTaskStatus ${TASK_STATUS} ${ACTIVITY_SUB_TASK_CODE}
            add_event "DEPLOYMENT_EXECUTION" "Failed" "SCHEDULER_DEPLOYMENT_FAILED" "Scheduler deployment failed"
            exit 1
        fi

    else

        logInfoMessage "SCHEDULER is not set to 'true', skipping scheduler"
        add_event "SCHEDULER_DEPLOYMENT" "Skipped" "SCHEDULER_DEPLOYMENT_SKIPPED" "Scheduler deployment skipped because SCHEDULER is not true"
    fi
else

    logErrorMessage "Neither SERVICE nor SCHEDULER is set to 'true', skipping both ECS & CRON deployment"
    logHint "Set SERVICE=true to deploy ECS services and/or SCHEDULER=true to update EventBridge scheduler rules."
    TASK_STATUS=1
    logDeploymentSummary "FAILED (nothing to deploy)"
    saveTaskStatus ${TASK_STATUS} ${ACTIVITY_SUB_TASK_CODE}
    add_event "DEPLOYMENT_EXECUTION" "Failed" "DEPLOYMENT_COMPONENTS_DISABLED" "Neither SERVICE nor SCHEDULER is set to true; ECS and scheduler deployment skipped"

    exit 1

fi

TASK_STATUS=$?
logDeploymentSummary "SUCCESS"
saveTaskStatus ${TASK_STATUS} ${ACTIVITY_SUB_TASK_CODE}