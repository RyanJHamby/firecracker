#!/usr/bin/env bash
# Runs the physical KASLR (#5661) tests that need /dev/kvm on a throwaway EC2
# instance with nested virtualization, copies the results back, and deletes
# everything it created (instance, key pair, security group), even on failure
# or Ctrl-C.
#
# Needs: AWS CLI v2 >= 2.33.21 with credentials (any of the usual ways:
# AWS_PROFILE, env vars, SSO), ssh, scp, curl. The account needs a default VPC.
#
# Usage:  PREFLIGHT=1 ./run-kvm-tests-aws.sh   # ~10 min, a few cents: launch, check
#                                              # KVM, devtool image, CI artifacts,
#                                              # patches; then tear down
#         ./run-kvm-tests-aws.sh               # the full run, about an hour
# Env:    AWS_REGION     (default us-east-1)
#         INSTANCE_TYPE  (default c7i.4xlarge; any C7i/M7i/R7i/C8i/M8i/R8i size,
#                        or a .metal type such as c7i.metal-24xl as a fallback)
#         SPOT=1         use a spot instance (about half price, may be reclaimed)
#         KEEP=1         leave the instance running for debugging (you delete it)
#         PATCHES        folder holding linux-loader-patches/ and firecracker-patches/
#                        (default: the folder above this script)
#         FROM_FORK=1           test the branches pushed to the forks, not the patch files
#         STEPS="unittests"     run only some of: integration evidence unittests checkbuild
#         KASLR_EVIDENCE_BOOTS  boots per setting for the PR evidence (default 20)
#         MAX_HOURS      the instance powers itself off and terminates after
#                        this many hours, whatever happens here (default 3)
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REGION=${AWS_REGION:-${AWS_DEFAULT_REGION:-us-east-1}}
TYPE=${INSTANCE_TYPE:-c7i.4xlarge}
PATCHES=${PATCHES:-$(dirname "$HERE")}
MAX_HOURS=${MAX_HOURS:-3}
MIN_CLI=2.33.21
SCRIPT_VERSION=2026-12-11b
TAG=kaslr-test-$(date +%Y%m%d-%H%M%S)
OUT=${OUT:-$PWD/$TAG}
SSH_USER=ec2-user
AMI_PARAM=/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64

log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() {
    log "ERROR: $*"
    exit 1
}
ec2() { aws ec2 --region "$REGION" "$@"; }

# --- Preflight: fail before creating anything --------------------------------
for c in aws ssh scp curl; do command -v "$c" >/dev/null || die "$c is not installed"; done
cli=$(aws --version 2>&1 | sed -n 's#^aws-cli/\([0-9.]*\).*#\1#p')
[[ -n $cli ]] || die "could not read the AWS CLI version"
[[ $(printf '%s\n%s\n' "$MIN_CLI" "$cli" | sort -V | head -1) == "$MIN_CLI" ]] ||
    die "AWS CLI $cli is too old for --cpu-options NestedVirtualization; need >= $MIN_CLI"
need=("$HERE/remote-tests.sh" "$HERE/test_kaslr_evidence.py" "$HERE/summarize_evidence.py")
[[ -n ${FROM_FORK:-} ]] ||
    need+=("$PATCHES"/linux-loader-patches/0001-*.patch "$PATCHES"/firecracker-patches/0004-*.patch)
for f in "${need[@]}"; do
    [[ -f $f ]] || die "missing $f (set PATCHES to the kaslr-5661 folder, or use FROM_FORK=1)"
done
log "script $SCRIPT_VERSION$([[ -n ${FROM_FORK:-} ]] && echo ', testing the branches pushed to the forks')"
account=$(aws sts get-caller-identity --query Account --output text) ||
    die "no AWS credentials (set AWS_PROFILE or run 'aws configure' / 'aws sso login')"
features=$(ec2 describe-instance-types --instance-types "$TYPE" \
    --query 'InstanceTypes[0].ProcessorInfo.SupportedFeatures' --output text) ||
    die "$TYPE is not offered in $REGION"
cpu_opts=()
if [[ $TYPE == *.metal* ]]; then
    log "$TYPE is bare metal: /dev/kvm is native, no nested virtualization needed"
else
    [[ $features == *nested-virtualization* ]] ||
        die "$TYPE does not support nested virtualization in $REGION (features: $features)"
    cpu_opts=(--cpu-options NestedVirtualization=enabled)
fi
vcpus=$(ec2 describe-instance-types --instance-types "$TYPE" \
    --query 'InstanceTypes[0].VCpuInfo.DefaultVCpus' --output text)
# Running On-Demand / Spot "Standard" (A, C, D, H, I, M, R, T, Z) vCPU quotas.
quota_code=L-1216C47A
[[ -n ${SPOT:-} ]] && quota_code=L-34B43A08
if quota=$(aws service-quotas get-service-quota --region "$REGION" --service-code ec2 \
    --quota-code "$quota_code" --query 'Quota.Value' --output text 2>/dev/null); then
    quota=${quota%.*}
    ((quota >= vcpus)) ||
        die "your $REGION vCPU quota is $quota, $TYPE needs $vcpus. Use INSTANCE_TYPE=c7i.2xlarge (8 vCPUs, slower) or request more in Service Quotas ($quota_code)"
    log "vCPU quota $quota, $TYPE needs $vcpus"
else
    log "WARNING: could not read the vCPU quota (no servicequotas permission?); continuing"
fi
vpc=$(ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)
[[ $vpc == vpc-* ]] || die "no default VPC in $REGION; pick another region with AWS_REGION"
ami=$(aws ssm get-parameter --region "$REGION" --name "$AMI_PARAM" --query Parameter.Value --output text) ||
    die "could not look up the Amazon Linux 2023 AMI"
myip=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
[[ $myip =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "could not find your public IPv4 address"
log "account $account, $REGION, $TYPE$([[ -n ${SPOT:-} ]] && echo ' (spot)'), AMI $ami, ssh from $myip"

# --- Cleanup runs on every exit ----------------------------------------------
KEYDIR=$(mktemp -d)
KEY=$KEYDIR/key.pem
instance='' sg='' keypair=''
# shellcheck disable=SC2329  # called by the EXIT trap
cleanup() {
    local rc=$?
    set +e
    if [[ -n ${KEEP:-} && -n $instance ]]; then
        log "KEEP=1: leaving $instance running. Key: $KEY. It still self-terminates after $MAX_HOURS h."
        log "Delete later: aws ec2 --region $REGION terminate-instances --instance-ids $instance; then delete security group $sg and key pair $keypair"
        exit "$rc"
    fi
    if [[ -n $instance ]]; then
        log "terminating $instance"
        ec2 terminate-instances --instance-ids "$instance" >/dev/null
        ec2 wait instance-terminated --instance-ids "$instance"
    fi
    if [[ -n $sg ]]; then
        log "deleting security group $sg"
        ec2 delete-security-group --group-id "$sg"
    fi
    if [[ -n $keypair ]]; then
        log "deleting key pair $keypair"
        ec2 delete-key-pair --key-name "$keypair"
    fi
    rm -rf "$KEYDIR"
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# --- Create -------------------------------------------------------------------
keypair=$TAG
ec2 create-key-pair --key-name "$keypair" --key-type ed25519 \
    --query KeyMaterial --output text >"$KEY"
chmod 600 "$KEY"

sg=$(ec2 create-security-group --group-name "$TAG" --vpc-id "$vpc" \
    --description "temporary ssh for KASLR tests" --query GroupId --output text)
ec2 authorize-security-group-ingress --group-id "$sg" \
    --protocol tcp --port 22 --cidr "$myip/32" >/dev/null

market=()
[[ -n ${SPOT:-} ]] && market=(--instance-market-options MarketType=spot)
# The instance powers itself off after MAX_HOURS, and power-off terminates it,
# so a lost laptop or a killed script can't leave it running for long.
userdata="#!/bin/sh
shutdown -h +$((MAX_HOURS * 60))"
instance=$(ec2 run-instances \
    --image-id "$ami" --instance-type "$TYPE" ${market[@]+"${market[@]}"} \
    ${cpu_opts[@]+"${cpu_opts[@]}"} \
    --key-name "$keypair" --security-group-ids "$sg" \
    --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=100,VolumeType=gp3,DeleteOnTermination=true}' \
    --instance-initiated-shutdown-behavior terminate \
    --user-data "$userdata" \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$TAG}]" \
    --query 'Instances[0].InstanceId' --output text)
log "launched $instance, waiting for it to run"
ec2 wait instance-running --instance-ids "$instance"
ip=$(ec2 describe-instances --instance-ids "$instance" \
    --query 'Reservations[0].Instances[0].PublicIpAddress' --output text)
[[ $ip != None && -n $ip ]] || die "instance has no public IP (default subnet without auto-assign?)"

ssh_opts=(-i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KEYDIR/known_hosts"
    -o ConnectTimeout=10 -o ServerAliveInterval=30 -o ServerAliveCountMax=10)
log "waiting for ssh on $ip"
for _ in $(seq 60); do
    ssh "${ssh_opts[@]}" "$SSH_USER@$ip" true 2>/dev/null && break
    sleep 5
done
ssh "${ssh_opts[@]}" "$SSH_USER@$ip" true || die "ssh to $ip never came up"

# --- Run ----------------------------------------------------------------------
log "copying patches and test scripts"
ssh "${ssh_opts[@]}" "$SSH_USER@$ip" 'mkdir -p kaslr/patches'
if [[ -z ${FROM_FORK:-} ]]; then
    scp -q "${ssh_opts[@]}" -r "$PATCHES/linux-loader-patches" "$PATCHES/firecracker-patches" \
        "$SSH_USER@$ip:kaslr/patches/"
fi
scp -q "${ssh_opts[@]}" "$HERE/remote-tests.sh" "$HERE/test_kaslr_evidence.py" \
    "$HERE/summarize_evidence.py" "$SSH_USER@$ip:kaslr/"

stage=full
[[ -n ${PREFLIGHT:-} ]] && stage=preflight
# Detached from this ssh session, so a dropped connection or a sleeping laptop
# doesn't kill the tests; the loop below follows the log and reconnects.
# shellcheck disable=SC2029  # expanding locally is the point
ssh "${ssh_opts[@]}" "$SSH_USER@$ip" \
    "cd kaslr && FROM_FORK='${FROM_FORK:-}' STAGE=$stage STEPS='${STEPS:-integration evidence unittests checkbuild}' KASLR_EVIDENCE_BOOTS=${KASLR_EVIDENCE_BOOTS:-20} nohup setsid bash remote-tests.sh patches >run.log 2>&1 </dev/null &"
log "running the $stage stage ($([[ $stage == full ]] && echo 'about an hour' || echo 'about 5 minutes')); output follows"
mkdir -p "$OUT"
offset=0
deadline=$((SECONDS + MAX_HOURS * 3600))
while ((SECONDS < deadline)); do
    # Check for DONE before reading, so the last read gets everything.
    finished=0
    ssh "${ssh_opts[@]}" "$SSH_USER@$ip" 'test -f kaslr/results/DONE' 2>/dev/null && finished=1
    # shellcheck disable=SC2029
    if ssh "${ssh_opts[@]}" "$SSH_USER@$ip" "tail -c +$((offset + 1)) kaslr/run.log 2>/dev/null" >>"$OUT/run.log"; then
        new=$(wc -c <"$OUT/run.log")
        tail -c +$((offset + 1)) "$OUT/run.log"
        offset=$new
        ((finished)) && break
    else
        log "lost the ssh connection; retrying (the tests keep running)"
    fi
    sleep 15
done

log "fetching results into $OUT"
scp -q "${ssh_opts[@]}" -r "$SSH_USER@$ip:kaslr/results/*" "$OUT/" ||
    log "WARNING: could not copy results back"
rc=$(cat "$OUT/EXIT" 2>/dev/null || echo 1)
echo
echo "================ SUMMARY ($OUT/SUMMARY) ================"
cat "$OUT/SUMMARY" 2>/dev/null || echo "(no summary; see $OUT/run.log)"
[[ -f $OUT/EVIDENCE.md ]] && echo && echo "PR evidence table: $OUT/EVIDENCE.md"
exit "$rc"
