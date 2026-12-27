<#
.SYNOPSIS
Creates the shared AWS resources, then deploys the destination and publisher pipelines in that order.

.EXAMPLE
PS> .\setup-pattern.ps1 -DestinationProfile default -DestinationRegion us-east-1 -PublisherProfile default -PublisherRegion us-east-1 -GitHubConnectionArn '<connection-arn>'

Run this command from the repository root to use the AWS CLI default profile and us-east-1 for both sides.

.EXAMPLE
PS> .\setup-pattern.ps1 -DestinationProfile china-deploy -DestinationRegion cn-north-1 -PublisherProfile us-publisher -PublisherRegion us-east-1 -GitHubConnectionArn '<connection-arn>'

For a cross-partition deployment, replace china-deploy and us-publisher with your AWS CLI profile names.

DestinationProfile identifies the AWS China account where the S3 source bucket and IAM upload user live.
DestinationRegion is the region of the source bucket and destination deployment pipeline. This example uses Beijing (cn-north-1). The IAM user is scoped to the account.
PublisherProfile identifies the commercial AWS account that runs the GitHub source pipeline and stores the China IAM user's access key pair in Secrets Manager.
PublisherRegion is the region of that pipeline and its Secrets Manager secret. This example uses us-east-1.

.PARAMETER GitHubConnectionArn
ARN of an available AWS CodeConnections GitHub connection in the publisher region. Authorize the connection for the source repository in the AWS console before running setup.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$DestinationProfile,
    [Parameter(Mandatory)]
    [string]$DestinationRegion,
    [Parameter(Mandatory)]
    [string]$PublisherProfile,
    [Parameter(Mandatory)]
    [string]$PublisherRegion,

    [Parameter(Mandatory)]
    [string]$GitHubConnectionArn,

    [string]$GitHubOwner,
    [string]$GitHubRepository,
    [string]$GitHubBranch
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/pattern-resources.ps1"

$getConnection = @('codeconnections', 'get-connection', '--connection-arn', $GitHubConnectionArn)
$connection = (Invoke-PatternAws $publisher $getConnection).Connection
if ($connection.ProviderType -ne 'GitHub' -or $connection.ConnectionStatus -ne 'AVAILABLE') {
    throw 'Use an AVAILABLE GitHub connection authorized for the source repository.'
}

$destinationPipeline = 'cd-pattern-via-s3-destination-pipeline'
$publisherPipelineStack = 'cd-pattern-via-s3-publisher-pipeline-stack'
$getPipeline = @('codepipeline', 'get-pipeline', '--name', $destinationPipeline)
$existingDestination = Invoke-PatternAws $destination $getPipeline -MissingError PipelineNotFoundException

$describeSecret = @('secretsmanager', 'describe-secret', '--secret-id', $secretName)
$secret = Invoke-PatternAws $publisher $describeSecret -MissingError ResourceNotFoundException
if ($secret.DeletedDate) {
    throw "Secret $secretName is scheduled for deletion."
}

if (!(Test-PatternBucket)) {
    $create = @('s3api', 'create-bucket', '--bucket', $bucket)
    if ($DestinationRegion -ne 'us-east-1') {
        $create += @('--create-bucket-configuration', "LocationConstraint=$DestinationRegion")
    }
    [void](Invoke-PatternAws $destination $create)
}

$iamUser = Invoke-PatternAws $destination (@('iam', 'get-user') + $userArgs) -MissingError NoSuchEntity
if (-not $iamUser) {
    [void](Invoke-PatternAws $destination (@('iam', 'create-user') + $userArgs))

    $partition = $identity.Arn.Split(':')[1]
    $resource = "arn:$($partition):s3:::$bucket/$objectKey"
    $document = @{
        Version = '2012-10-17'
        Statement = @(
            @{
                Effect   = 'Allow'
                Action   = 's3:PutObject'
                Resource = $resource
            }
        )
    }
    $policyFile = [IO.Path]::GetTempFileName()
    try {
        [IO.File]::WriteAllText($policyFile, ($document | ConvertTo-Json -Depth 4))
        [void](Invoke-PatternAws $destination (@('iam', 'put-user-policy', '--policy-name', $policyName,
            '--policy-document', "file://$policyFile") + $userArgs))
    } finally {
        Remove-Item -LiteralPath $policyFile -Force
    }
}

$keys = (Invoke-PatternAws $destination (@('iam', 'list-access-keys') + $userArgs)).AccessKeyMetadata
if ($secret) {
    $value = Invoke-PatternAws $publisher @('secretsmanager', 'get-secret-value', '--secret-id', $secretName) -Sensitive
    $credentials = $value.SecretString | ConvertFrom-Json -ErrorAction SilentlyContinue
    if (@($keys).Count -ne 1 -or $keys.Status -ne 'Active' -or
        $keys.AccessKeyId -cne $credentials.accessKeyId -or !$credentials.secretAccessKey) {
        throw "Secret $secretName does not match the single active key expected for $user."
    }
} else {
    if ($keys) {
        throw "IAM user $user already has access keys but $secretName is missing. Review the existing keys before retrying."
    }
    $secretFile = [IO.Path]::GetTempFileName()
    $key = $null
    try {
        $key = (Invoke-PatternAws $destination (@('iam', 'create-access-key') + $userArgs) -Sensitive).AccessKey
        $credentials = @{ accessKeyId = $key.AccessKeyId; secretAccessKey = $key.SecretAccessKey }
        [IO.File]::WriteAllText($secretFile, ($credentials | ConvertTo-Json -Compress))
        $secret = Invoke-PatternAws $publisher @('secretsmanager', 'create-secret', '--name', $secretName,
            '--secret-string', "file://$secretFile") -Sensitive
    } catch {
        if ($key) {
            # The secret may have been created even if the CLI reported an error.
            $storedSecret = Invoke-PatternAws $publisher $describeSecret -MissingError ResourceNotFoundException
            if (-not $storedSecret) {
                $deleteKey = @('iam', 'delete-access-key', '--access-key-id', $key.AccessKeyId) + $userArgs
                [void](Invoke-PatternAws $destination $deleteKey -MissingError NoSuchEntity)
            }
        }
        throw
    } finally {
        Remove-Item -LiteralPath $secretFile -Force
    }
}

Write-Host "Source bucket $bucket"
Write-Host "Source object $objectKey"
Write-Host "Destination credentials secret ARN $($secret.ARN)"

if ($existingDestination) {
    Write-Host "Using existing destination pipeline $destinationPipeline"
} else {
    $previousProfile = $env:AWS_PROFILE
    try {
        $env:AWS_PROFILE = $DestinationProfile
        & "$PSScriptRoot/deploy.ps1" -Setup -Region $DestinationRegion
    } finally {
        $env:AWS_PROFILE = $previousProfile
    }
}

$publisherDeploy = @(
    'cdk', 'deploy', $publisherPipelineStack,
    '--profile', $PublisherProfile,
    '--parameters', "GitHubConnectionArn=$GitHubConnectionArn",
    '--parameters', "SourceBucketName=$bucket",
    '--parameters', "SourceBucketRegion=$DestinationRegion",
    '--parameters', "DestinationCredentialsSecretArn=$($secret.ARN)"
)
if ($GitHubOwner) {
    $publisherDeploy += @('--parameters', "GitHubOwner=$GitHubOwner")
}
if ($GitHubRepository) {
    $publisherDeploy += @('--parameters', "GitHubRepository=$GitHubRepository")
}
if ($GitHubBranch) {
    $publisherDeploy += @('--parameters', "GitHubBranch=$GitHubBranch")
}

$previousRegion = $env:AWS_REGION
$previousDefaultRegion = $env:AWS_DEFAULT_REGION
Push-Location (Join-Path $PSScriptRoot 'cd-pattern-via-s3-publisher-pipeline')
try {
    $env:AWS_REGION = $PublisherRegion
    $env:AWS_DEFAULT_REGION = $PublisherRegion
    npm.cmd ci
    if ($LASTEXITCODE -ne 0) {
        throw "Installing publisher dependencies failed (exit $LASTEXITCODE)."
    }

    npx.cmd @publisherDeploy
    if ($LASTEXITCODE -ne 0) {
        throw "Deploying the publisher pipeline failed (exit $LASTEXITCODE)."
    }
} finally {
    Pop-Location
    $env:AWS_REGION = $previousRegion
    $env:AWS_DEFAULT_REGION = $previousDefaultRegion
}
