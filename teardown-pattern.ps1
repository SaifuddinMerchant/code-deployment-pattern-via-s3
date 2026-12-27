<#
.SYNOPSIS
Deletes the pipeline and Lambda workload stacks, removes the source bucket and IAM user, and schedules the secret for deletion.

.EXAMPLE
PS> .\teardown-pattern.ps1 -DestinationProfile default -DestinationRegion us-east-1 -PublisherProfile default -PublisherRegion us-east-1 -WhatIf

Run from the repository root to preview teardown using the AWS CLI default profile and us-east-1 for both sides. Remove -WhatIf when ready to confirm deletion.

.EXAMPLE
PS> .\teardown-pattern.ps1 -DestinationProfile china-deploy -DestinationRegion cn-north-1 -PublisherProfile us-publisher -PublisherRegion us-east-1 -WhatIf

Use the same profiles and regions as setup. Replace china-deploy and us-publisher with your AWS CLI profile names.

DestinationProfile identifies the AWS China account that owns the S3 source bucket and IAM upload user.
DestinationRegion identifies the bucket's region. This example uses Beijing (cn-north-1). The IAM user is scoped to the account.
PublisherProfile identifies the commercial AWS account that runs the GitHub source pipeline and holds the Secrets Manager secret.
PublisherRegion identifies the secret's region. This example uses us-east-1.

Wait for pipeline runs to finish, then remove -WhatIf to confirm teardown.
The script waits for CloudFormation to delete the publisher pipeline, destination pipeline, and Lambda workload stacks before removing the source bucket and IAM credentials.
It schedules the secret for deletion after seven days.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [string]$DestinationProfile,

    [Parameter(Mandatory)]
    [string]$DestinationRegion,

    [Parameter(Mandatory)]
    [string]$PublisherProfile,

    [Parameter(Mandatory)]
    [string]$PublisherRegion
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/pattern-resources.ps1"

function Get-PatternSourceVersions {
    $listing = Invoke-PatternAws $destination (@('s3api', 'list-object-versions') + $bucketArgs)
    $sourceVersions = @($listing.Versions) + @($listing.DeleteMarkers) |
        Where-Object { $_ }
    $unrelatedVersions = $sourceVersions | Where-Object { $_.Key -cne $objectKey }
    if ($unrelatedVersions) {
        throw "Bucket $bucket contains unrelated objects or versions. Move or remove them before teardown."
    }
    return $sourceVersions
}

# Check for unrelated bucket contents and IAM permissions before prompting.
$bucketExists = Test-PatternBucket
if ($bucketExists) {
    [void](Get-PatternSourceVersions)
}

$iamUser = Invoke-PatternAws $destination (@('iam', 'get-user') + $userArgs) -MissingError NoSuchEntity
if ($iamUser) {
    $existingPolicyNames = Get-PatternUserPolicyNames
    $keyListing = Invoke-PatternAws $destination (@('iam', 'list-access-keys') + $userArgs)
    $accessKeys = $keyListing.AccessKeyMetadata
}

$describeSecret = @('secretsmanager', 'describe-secret', '--secret-id', $secretName)
$secret = Invoke-PatternAws $publisher $describeSecret -MissingError ResourceNotFoundException

$listStacks = @('cloudformation', 'list-stacks')
$publisherStacks = (Invoke-PatternAws $publisher $listStacks).StackSummaries
$destinationStacks = (Invoke-PatternAws $destination $listStacks).StackSummaries
$publisherStackName = 'cd-pattern-via-s3-publisher-pipeline-stack'
$stacksToDelete = @(
    $publisherStacks | Where-Object { $_.StackName -ceq $publisherStackName -and $_.StackStatus -ne 'DELETE_COMPLETE' }
    foreach ($stackName in @('cd-pattern-via-s3-destination-pipeline-stack', 'Dev-Application')) {
        $destinationStacks | Where-Object { $_.StackName -ceq $stackName -and $_.StackStatus -ne 'DELETE_COMPLETE' }
    }
)

$resourceNames = @($stacksToDelete.StackName; $bucket; $user; $secretName) | Where-Object { $_ }
if (-not $PSCmdlet.ShouldProcess(($resourceNames -join ', '), 'Delete pattern stacks and resources')) {
    return
}

foreach ($stack in $stacksToDelete) {
    $stackContext = $destination
    if ($stack.StackName -ceq $publisherStackName) {
        $stackContext = $publisher
    }

    $stackArgs = @('--stack-name', $stack.StackId)
    if ($stack.StackStatus -ne 'DELETE_IN_PROGRESS') {
        Write-Host "Deleting CloudFormation stack $($stack.StackName)"
        [void](Invoke-PatternAws $stackContext (@('cloudformation', 'delete-stack') + $stackArgs))
    }
    Write-Host "Waiting for CloudFormation stack $($stack.StackName) to be deleted"
    [void](Invoke-PatternAws $stackContext (@('cloudformation', 'wait', 'stack-delete-complete') + $stackArgs))
}

# Revoke upload credentials before emptying the bucket.
if ($iamUser) {
    foreach ($key in $accessKeys) {
        $deleteKey = @('iam', 'delete-access-key', '--access-key-id', $key.AccessKeyId) + $userArgs
        [void](Invoke-PatternAws $destination $deleteKey -MissingError NoSuchEntity)
    }
    if ($existingPolicyNames -ccontains $policyName) {
        $deletePolicy = @('iam', 'delete-user-policy', '--policy-name', $policyName) + $userArgs
        [void](Invoke-PatternAws $destination $deletePolicy -MissingError NoSuchEntity)
    }
    [void](Invoke-PatternAws $destination (@('iam', 'delete-user') + $userArgs) -MissingError NoSuchEntity)
}

if ($bucketExists) {
    foreach ($version in Get-PatternSourceVersions) {
        $deleteVersion = @(
            's3api', 'delete-object',
            '--key', $version.Key,
            '--version-id', $version.VersionId
        ) + $bucketArgs
        [void](Invoke-PatternAws $destination $deleteVersion)
    }
    [void](Invoke-PatternAws $destination (@('s3api', 'delete-bucket') + $bucketArgs) -MissingError NoSuchBucket)
}

if ($secret -and -not $secret.DeletedDate) {
    $deleteSecret = @(
        'secretsmanager', 'delete-secret',
        '--secret-id', $secret.ARN,
        '--recovery-window-in-days', '7'
    )
    [void](Invoke-PatternAws $publisher $deleteSecret -MissingError ResourceNotFoundException)
    Write-Host "Secret $secretName is scheduled for deletion in seven days."
}

Write-Host 'Pattern teardown complete.'
