# Lets GitHub Actions in this repo reach AWS without stored keys (Task 15). Three roles:
#  - apply: up/down and the apply after a merge, only from runs on main (a merge or a
#           manually started run; the ruleset allows no other way onto main);
#  - plan:  read-only, only from pull_request runs (Task 16);
#  - scan:  the health scan's reads after an up, from runs on main (Task 30).
# Applied locally by an admin, never by CI: the apply role is denied from changing
# any of the roles or policies, so a pending diff here makes a CI run fail with AccessDenied.
# GitHub issues the immutable subject format (repo:OWNER@ID/REPO@ID:...) for repos
# created after 2026-07-15, which this repo is.
data "tls_certificate" "github_actions" {
  url = "https://token.actions.githubusercontent.com/.well-known/openid-configuration"
}

locals {
  account_id        = data.aws_caller_identity.current.account_id
  github_sub_prefix = "repo:${var.github_owner}@${var.github_owner_id}/fleet-homelab-infra@${var.github_repo_id}"

  # Every IAM role the apply role manages, by exact name, and the one service each may be
  # passed to. Fleet's two are the module's default names (fleet_config.iam); the timer's
  # are in nightly.tf. The CI roles themselves aren't here: they're applied locally.
  ci_managed_roles = {
    "fleet-role"                      = "ecs-tasks.amazonaws.com"
    "fleet-execution-role"            = "ecs-tasks.amazonaws.com"
    "${local.nightly_name}-function"  = "lambda.amazonaws.com"
    "${local.nightly_name}-scheduler" = "scheduler.amazonaws.com"
  }
}

resource "aws_iam_openid_connect_provider" "github_actions" {
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.github_actions.certificates[0].sha1_fingerprint]
}

# ---------- Apply role: up / down / apply-on-merge, runs on main only ----------

resource "aws_iam_role" "github_actions_apply" {
  name = "fleet-homelab-github-actions"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github_actions.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = "${local.github_sub_prefix}:ref:refs/heads/main"
        }
      }
    }]
  })
}

data "aws_iam_policy_document" "github_actions_apply" {
  # Every AWS service the stack touches, derived from the resource types the
  # root module + addons actually create (not guessed): VPC/EC2, RDS, ElastiCache,
  # ECS + Application Auto Scaling (byo-ecs creates aws_appautoscaling_*), ELB,
  # WAFv2, CloudWatch (+ Logs), SES, Route 53, ACM, Firehose, Budgets.
  # Lambda, Scheduler and SNS only for the nightly timer, in their own statement below.
  statement {
    sid    = "CoreInfraServices"
    effect = "Allow"
    actions = [
      "ec2:*", "rds:*", "elasticache:*", "ecs:*", "application-autoscaling:*",
      "elasticloadbalancing:*", "wafv2:*", "cloudwatch:*", "logs:*", "ses:*",
      "sesv2:*", "route53:*", "acm:*", "firehose:*", "budgets:*",
      "sts:GetCallerIdentity",
    ]
    resources = ["*"]
  }

  # The nightly timer (nightly.tf, Task 37): its function, schedule and alert topic are
  # all named fleet-homelab-*. Its two SSM parameters are set by hand, never by CI.
  statement {
    sid     = "NightlyTimer"
    effect  = "Allow"
    actions = ["lambda:*", "scheduler:*", "sns:*"]
    resources = [
      "arn:aws:lambda:*:${local.account_id}:function:fleet-homelab-*",
      "arn:aws:scheduler:*:${local.account_id}:schedule/default/fleet-homelab-*",
      "arn:aws:sns:*:${local.account_id}:fleet-homelab-*",
    ]
  }

  # Secrets Manager: every secret this stack creates is named fleet* (fleet-scep,
  # fleet-homelab/fleet-server-private-key, fleet-homelab-database-password).
  statement {
    sid       = "SecretsManagerFleetOnly"
    effect    = "Allow"
    actions   = ["secretsmanager:*"]
    resources = ["arn:aws:secretsmanager:*:${local.account_id}:secret:fleet*"]
  }

  statement {
    sid       = "SecretsManagerList"
    effect    = "Allow"
    actions   = ["secretsmanager:ListSecrets"]
    resources = ["*"]
  }

  # KMS: this deployment uses AWS-managed keys only (no CMKs), so no key
  # creation/policy-editing. Use of those keys is allowed only when a stack
  # service is the caller.
  statement {
    sid       = "KmsRead"
    effect    = "Allow"
    actions   = ["kms:Describe*", "kms:List*", "kms:Get*"]
    resources = ["*"]
  }

  statement {
    sid       = "KmsUseViaStackServices"
    effect    = "Allow"
    actions   = ["kms:CreateGrant", "kms:Decrypt", "kms:Encrypt", "kms:GenerateDataKey*", "kms:ReEncrypt*"]
    resources = ["*"]
    condition {
      test     = "StringLike"
      variable = "kms:ViaService"
      values = [
        "rds.*.amazonaws.com", "elasticache.*.amazonaws.com", "secretsmanager.*.amazonaws.com",
        "s3.*.amazonaws.com", "logs.*.amazonaws.com", "firehose.*.amazonaws.com",
        "ecs.*.amazonaws.com", "ec2.*.amazonaws.com", "ses.*.amazonaws.com",
      ]
    }
  }

  # S3: this project's own buckets (fleet-homelab-tfstate-*, -osquery-*, -audit) plus the
  # ECS module's software-installers bucket, which the module names itself with the
  # default prefix fleet-software-installers- (verified in byo-ecs variables.tf).
  statement {
    sid     = "ProjectS3Buckets"
    effect  = "Allow"
    actions = ["s3:*"]
    resources = [
      "arn:aws:s3:::fleet-homelab-*", "arn:aws:s3:::fleet-homelab-*/*",
      "arn:aws:s3:::fleet-software-installers-*", "arn:aws:s3:::fleet-software-installers-*/*",
    ]
  }

  # IAM read is account-wide (Terraform refresh needs it); IAM *write* is limited to
  # role/policy names the stack creates: fleet* (byo-ecs's fleet-role / fleet-execution-role,
  # this project's own names) and terraform-* (the AWS provider's auto-generated name for
  # resources with no explicit name — the Firehose roles and the SES/MDM policies have none,
  # verified in the addon source). Unlike a bare "*", this stops the role from touching any
  # existing role in the account (your SSO admin role, service roles) — e.g. rewriting its
  # trust policy and assuming it. If a first apply hits AccessDenied on an IAM ARN outside
  # these patterns, the error names it: widen this locally and re-apply.
  statement {
    sid       = "IamRead"
    effect    = "Allow"
    actions   = ["iam:Get*", "iam:List*"]
    resources = ["*"]
  }

  # Roles by exact name, not a pattern: the stack's roles (local.ci_managed_roles) and no
  # others, so a run on main can't create a new role with a broad policy and hand it to a
  # service it can start. A new role in the stack has to be added there, or its apply fails
  # with AccessDenied. It can still widen these roles' own policies, which a permissions
  # boundary would stop, but Fleet's module creates its two ECS roles without a boundary
  # option, so one can't be required here (plan Task 42).
  statement {
    sid    = "IamManageStackRoles"
    effect = "Allow"
    actions = [
      "iam:CreateRole", "iam:DeleteRole", "iam:TagRole", "iam:UntagRole", "iam:UpdateRole",
      "iam:UpdateAssumeRolePolicy", "iam:PutRolePolicy", "iam:DeleteRolePolicy",
      "iam:AttachRolePolicy", "iam:DetachRolePolicy",
    ]
    resources = [for name in keys(local.ci_managed_roles) : "arn:aws:iam::${local.account_id}:role/${name}"]
  }

  # Managed policies keep patterns: the MDM and SES modules name theirs terraform-<random>.
  # A policy grants nothing until it's attached, and only the roles above can attach one.
  statement {
    sid    = "IamManageStackPolicies"
    effect = "Allow"
    actions = [
      "iam:CreatePolicy", "iam:DeletePolicy", "iam:CreatePolicyVersion", "iam:DeletePolicyVersion",
      "iam:TagPolicy", "iam:UntagPolicy",
    ]
    resources = [
      "arn:aws:iam::${local.account_id}:policy/fleet*", "arn:aws:iam::${local.account_id}:policy/terraform-*",
    ]
  }

  # Each role may only be handed to the one service that uses it (local.ci_managed_roles):
  # Fleet's task and execution roles to ECS tasks, the nightly timer's to Lambda and
  # Scheduler. A PassRole AccessDenied after adding a role means adding it there.
  dynamic "statement" {
    for_each = toset(distinct(values(local.ci_managed_roles)))
    content {
      sid     = "PassStackRolesTo${replace(title(replace(split(".", statement.value)[0], "-", " ")), " ", "")}"
      effect  = "Allow"
      actions = ["iam:PassRole"]
      resources = [
        for name, service in local.ci_managed_roles : "arn:aws:iam::${local.account_id}:role/${name}" if service == statement.value
      ]
      condition {
        test     = "StringEquals"
        variable = "iam:PassedToService"
        values   = [statement.value]
      }
    }
  }

  statement {
    sid       = "ServiceLinkedRoles"
    effect    = "Allow"
    actions   = ["iam:CreateServiceLinkedRole"]
    resources = ["arn:aws:iam::*:role/aws-service-role/*"]
  }

  # No IAM *user* write actions and no OIDC-provider write actions are granted at all:
  # Task 17's aws_iam_user/access key and the OIDC provider above are applied locally
  # by an admin; CI only refreshes them (read-only). A CI role that could PutUserPolicy
  # on a user it can also mint access keys for would be an admin-in-two-steps.

  # The role cannot change its own (or the plan role's) trust, policies, or boundary.
  statement {
    sid    = "DenyChangingCiRolesAndPolicies"
    effect = "Deny"
    actions = [
      "iam:UpdateAssumeRolePolicy", "iam:PutRolePolicy", "iam:DeleteRolePolicy", "iam:AttachRolePolicy",
      "iam:DetachRolePolicy", "iam:UpdateRole", "iam:DeleteRole", "iam:TagRole", "iam:UntagRole",
      "iam:PutRolePermissionsBoundary", "iam:DeleteRolePermissionsBoundary",
      "iam:CreatePolicyVersion", "iam:DeletePolicyVersion", "iam:SetDefaultPolicyVersion",
      "iam:DeletePolicy", "iam:TagPolicy", "iam:UntagPolicy",
    ]
    resources = [
      "arn:aws:iam::${local.account_id}:role/fleet-homelab-github-actions*",
      "arn:aws:iam::${local.account_id}:policy/fleet-homelab-github-actions*",
    ]
  }

  # Belt and braces on top of the name scoping: no fully-broad managed policy on any role.
  statement {
    sid       = "DenyAttachingBroadManagedPolicies"
    effect    = "Deny"
    actions   = ["iam:AttachRolePolicy"]
    resources = ["*"]
    condition {
      test     = "ArnEquals"
      variable = "iam:PolicyARN"
      values = [
        "arn:aws:iam::aws:policy/AdministratorAccess",
        "arn:aws:iam::aws:policy/PowerUserAccess",
        "arn:aws:iam::aws:policy/IAMFullAccess",
      ]
    }
  }

  # The role authenticates via OIDC and never needs to assume anything. Same-account
  # trust policies that name this role's ARN would otherwise grant AssumeRole with no
  # identity-policy Allow at all, so a role it creates could hand it new powers.
  statement {
    sid       = "DenyAssumingOtherRoles"
    effect    = "Deny"
    actions   = ["sts:AssumeRole"]
    resources = ["*"]
  }

  # Fargate-only stack: nothing it manages launches a raw EC2 instance.
  statement {
    sid       = "DenyStandaloneComputeLaunch"
    effect    = "Deny"
    actions   = ["ec2:RunInstances"]
    resources = ["*"]
  }
}

resource "aws_iam_policy" "github_actions_apply" {
  name   = "fleet-homelab-github-actions"
  policy = data.aws_iam_policy_document.github_actions_apply.json
}

resource "aws_iam_role_policy_attachment" "github_actions_apply" {
  role       = aws_iam_role.github_actions_apply.name
  policy_arn = aws_iam_policy.github_actions_apply.arn
}

# ---------- Plan role: read-only, pull_request context only (Task 16) ----------

resource "aws_iam_role" "github_actions_plan" {
  name = "fleet-homelab-github-actions-plan"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github_actions.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = "${local.github_sub_prefix}:pull_request"
        }
      }
    }]
  })
}

data "aws_iam_policy_document" "github_actions_plan" {
  # Describe/List/Get only, for the services the state tracks. Deliberately not the
  # AWS-managed ReadOnlyAccess policy, which would also allow reading the contents
  # of every S3 bucket in the account. A plan that hits AccessDenied on a read call
  # names it: add it here (locally).
  statement {
    sid    = "ReadStackServices"
    effect = "Allow"
    actions = [
      "ec2:Describe*", "rds:Describe*", "rds:List*", "elasticache:Describe*", "elasticache:List*",
      "ecs:Describe*", "ecs:List*", "application-autoscaling:Describe*", "application-autoscaling:List*",
      "elasticloadbalancing:Describe*", "wafv2:Get*", "wafv2:List*", "wafv2:Describe*",
      "cloudwatch:Describe*", "cloudwatch:Get*", "cloudwatch:List*", "logs:Describe*", "logs:ListTagsForResource",
      "ses:Get*", "ses:List*", "ses:Describe*", "sesv2:Get*", "sesv2:List*", "route53:Get*", "route53:List*",
      "acm:Describe*", "acm:List*", "firehose:Describe*", "firehose:List*", "budgets:ViewBudget", "budgets:ListTagsForResource",
      "iam:Get*", "iam:List*", "kms:Describe*", "kms:List*", "kms:Get*", "sts:GetCallerIdentity", "tag:GetResources",
    ]
    resources = ["*"]
  }

  # The nightly timer's reads, on its own resources only: GetFunction returns a
  # function's environment and code, so no other function in the account is readable.
  statement {
    sid     = "ReadNightlyTimer"
    effect  = "Allow"
    actions = ["lambda:Get*", "lambda:List*", "scheduler:Get*", "scheduler:List*", "sns:Get*", "sns:List*"]
    resources = [
      "arn:aws:lambda:*:${local.account_id}:function:fleet-homelab-*",
      "arn:aws:scheduler:*:${local.account_id}:schedule/default/fleet-homelab-*",
      "arn:aws:sns:*:${local.account_id}:fleet-homelab-*",
    ]
  }

  # Terraform's refresh reads secret_version resources (the private key, the Aurora
  # password) — unavoidable for a real plan, and the state file it reads holds the same
  # values in plaintext anyway. Scoped to fleet* secrets only.
  statement {
    sid       = "ReadFleetSecrets"
    effect    = "Allow"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret", "secretsmanager:GetResourcePolicy", "secretsmanager:ListSecrets"]
    resources = ["*"]
    condition {
      test     = "StringLike"
      variable = "secretsmanager:SecretId"
      values   = ["arn:aws:secretsmanager:*:${local.account_id}:secret:fleet*"]
    }
  }

  # Bucket-level reads on project buckets (config only), object reads on the state bucket only —
  # not the osquery/audit log buckets' contents. The plan runs with -lock=false (Task 16), so
  # it needs no S3 write at all.
  statement {
    sid       = "ReadProjectBucketConfig"
    effect    = "Allow"
    actions   = ["s3:Get*", "s3:List*"]
    resources = ["arn:aws:s3:::fleet-homelab-*", "arn:aws:s3:::fleet-software-installers-*"]
  }

  statement {
    sid       = "ReadTerraformState"
    effect    = "Allow"
    actions   = ["s3:GetObject"]
    resources = ["arn:aws:s3:::fleet-homelab-tfstate-*/*"]
  }
}

resource "aws_iam_policy" "github_actions_plan" {
  name   = "fleet-homelab-github-actions-plan"
  policy = data.aws_iam_policy_document.github_actions_plan.json
}

resource "aws_iam_role_policy_attachment" "github_actions_plan" {
  role       = aws_iam_role.github_actions_plan.name
  policy_arn = aws_iam_policy.github_actions_plan.arn
}

# ---------- Scan role: read-only health scan after an up (Task 30 Step 4), and the
# daily check for a newer Aurora version ----------

# The same trust as the apply role (runs on main), with only the reads
# scripts/health-scan.sh and scripts/aurora-target.sh make. Its own role, so the job that sends the scan to Claude
# never holds the apply role's write access.
resource "aws_iam_role" "github_actions_scan" {
  name = "fleet-homelab-github-actions-scan"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github_actions.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = "${local.github_sub_prefix}:ref:refs/heads/main"
        }
      }
    }]
  })
}

data "aws_iam_policy_document" "github_actions_scan" {
  # The daily check for a newer Aurora version (scripts/aurora-target.sh). AWS's version
  # lists, nothing about this account.
  statement {
    sid       = "ReadAuroraVersions"
    effect    = "Allow"
    actions   = ["rds:DescribeDBEngineVersions", "rds:DescribeOrderableDBInstanceOptions"]
    resources = ["*"]
  }

  # Exactly the calls the scan makes. Adding a check to the script that calls something
  # else reads "couldn't read" in CI until it's added here (locally).
  statement {
    sid    = "ReadStackHealth"
    effect = "Allow"
    actions = [
      "cloudwatch:GetMetricStatistics", "ecs:DescribeServices", "ecs:ListTasks", "ecs:DescribeTasks",
      "logs:DescribeLogGroups", "logs:GetQueryResults", "elasticloadbalancing:DescribeLoadBalancers",
      "elasticloadbalancing:DescribeTargetGroups", "elasticloadbalancing:DescribeTargetHealth",
      "rds:DescribeDBClusters", "rds:DescribeEvents", "rds:DescribePendingMaintenanceActions",
      "elasticache:DescribeEvents", "ses:GetAccount", "ses:GetSendStatistics", "acm:ListCertificates",
      "acm:DescribeCertificate", "budgets:ViewBudget",
    ]
    resources = ["*"]
  }

  # Logs Insights queries, on Fleet's log group only (the ECS module names it terraform-*).
  statement {
    sid       = "QueryFleetLogs"
    effect    = "Allow"
    actions   = ["logs:StartQuery"]
    resources = ["arn:aws:logs:*:${local.account_id}:log-group:terraform-*"]
  }
}

resource "aws_iam_policy" "github_actions_scan" {
  name   = "fleet-homelab-github-actions-scan"
  policy = data.aws_iam_policy_document.github_actions_scan.json
}

resource "aws_iam_role_policy_attachment" "github_actions_scan" {
  role       = aws_iam_role.github_actions_scan.name
  policy_arn = aws_iam_policy.github_actions_scan.arn
}

# The role ARNs hold the account ID, so they're sensitive (terraform output -raw still
# prints them, for the GitHub secrets).
output "github_actions_apply_role_arn" {
  value     = aws_iam_role.github_actions_apply.arn
  sensitive = true
}

output "github_actions_plan_role_arn" {
  value     = aws_iam_role.github_actions_plan.arn
  sensitive = true
}

output "github_actions_scan_role_arn" {
  value     = aws_iam_role.github_actions_scan.arn
  sensitive = true
}
