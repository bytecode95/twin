param(
    [string]$Environment = "dev",   # dev | test | prod
    [string]$ProjectName = "twin"
)
$ErrorActionPreference = "Stop"

# Native commands (terraform, npm, uv, aws) do not stop the script on failure in
# PowerShell, so check the exit code after each one.
function Assert-Success([string]$Step) {
    if ($LASTEXITCODE -ne 0) {
        throw "$Step failed (exit code $LASTEXITCODE). Stopping."
    }
}

Write-Host "Deploying $ProjectName to $Environment ..." -ForegroundColor Green

# The Lambda needs the OpenAI key; Terraform reads it from TF_VAR_openai_api_key
if (-not $env:TF_VAR_openai_api_key) {
    throw "TF_VAR_openai_api_key is not set. Run: `$env:TF_VAR_openai_api_key = sk-..."
}

# 1. Build Lambda package
Set-Location (Split-Path $PSScriptRoot -Parent)   # project root
Write-Host "Building Lambda package..." -ForegroundColor Yellow
Set-Location backend
uv run deploy.py
Assert-Success "Lambda package build"
Set-Location ..

# 2. Terraform workspace & apply
Set-Location terraform
$awsAccountId = aws sts get-caller-identity --query Account --output text
$awsRegion = if ($env:DEFAULT_AWS_REGION) { $env:DEFAULT_AWS_REGION } else { "us-east-1" }
terraform init -input=false `
  -backend-config="bucket=twin-terraform-state-$awsAccountId" `
  -backend-config="key=$Environment/terraform.tfstate" `
  -backend-config="region=$awsRegion" `
  -backend-config="dynamodb_table=twin-terraform-locks" `
  -backend-config="encrypt=true"
Assert-Success "terraform init"

if (-not (terraform workspace list | Select-String $Environment)) {
    terraform workspace new $Environment
    Assert-Success "terraform workspace new"
} else {
    terraform workspace select $Environment
    Assert-Success "terraform workspace select"
}

if ($Environment -eq "prod") {
    terraform apply -var-file="prod.tfvars" -var="project_name=$ProjectName" -var="environment=$Environment" -auto-approve
} else {
    terraform apply -var="project_name=$ProjectName" -var="environment=$Environment" -auto-approve
}
Assert-Success "terraform apply"

$ApiUrl         = terraform output -raw api_gateway_url
Assert-Success "reading api_gateway_url"
$FrontendBucket = terraform output -raw s3_frontend_bucket
Assert-Success "reading s3_frontend_bucket"
$CustomUrl      = terraform output -raw custom_domain_url
if ($LASTEXITCODE -ne 0) { $CustomUrl = "" }

if (-not $ApiUrl -or -not $FrontendBucket) {
    throw "Terraform outputs are empty. Stopping before the frontend build."
}

# 3. Build + deploy frontend
Set-Location ..\frontend

# Create production environment file with API URL (UTF-8 without BOM)
Write-Host "Setting API URL for production..." -ForegroundColor Yellow
[System.IO.File]::WriteAllText("$PWD\.env.production", "NEXT_PUBLIC_API_URL=$ApiUrl`n")

npm install
Assert-Success "npm install"
npm run build
Assert-Success "npm run build"
aws s3 sync .\out "s3://$FrontendBucket/" --delete
Assert-Success "aws s3 sync"
Set-Location ..

# 4. Final summary
$CfUrl = terraform -chdir=terraform output -raw cloudfront_url
Write-Host "Deployment complete!" -ForegroundColor Green
Write-Host "CloudFront URL : $CfUrl" -ForegroundColor Cyan
if ($CustomUrl) {
    Write-Host "Custom domain  : $CustomUrl" -ForegroundColor Cyan
}
Write-Host "API Gateway    : $ApiUrl" -ForegroundColor Cyan
