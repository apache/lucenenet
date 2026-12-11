# -----------------------------------------------------------------------------------
#
# Licensed to the Apache Software Foundation (ASF) under one or more
# contributor license agreements.  See the NOTICE file distributed with
# this work for additional information regarding copyright ownership.
# The ASF licenses this file to You under the Apache License, Version 2.0
# (the ""License""); you may not use this file except in compliance with
# the License.  You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an ""AS IS"" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# -----------------------------------------------------------------------------------

# PositionalBinding is disabled so that a mistyped switch (for example "BaseUrl" without the leading "-")
# fails with a clear PowerShell error instead of silently being bound to another parameter.
[CmdletBinding(PositionalBinding = $false)]
param (
    [Parameter(Mandatory)]
    [ValidatePattern('\d+?\.\d+?\.\d+?(?:\.\d+?)?(?:-\w+)?')]
    [string] $LuceneNetVersion,
    [switch] $ServeDocs = $false,
    [switch] $Clean = $false,
    [switch] $DisableMetaData = $false,
    [switch] $DisableBuild = $false,
    [switch] $DisablePlugins = $false,
    # Validated here because docfx exits with -1 and no output when given a --logLevel it can't parse.
    [Parameter(Mandatory = $false)]
    [ValidateSet('Diagnostic', 'Verbose', 'Info', 'Suggestion', 'Warning', 'Error')]
    [string] $LogLevel = 'Warning',
    [Parameter(Mandatory = $false)]
    [string] $BaseUrl = 'https://lucenenet.apache.org/docs/',
    [Parameter(Mandatory = $false)]
    [int] $StagingPort = 8080,
    # Number of docfx projects to build concurrently. Set to 1 to build everything serially.
    # Named to match the $maximumParallelJobs property used by the psake build in .build/runbuild.ps1.
    [Parameter(Mandatory = $false)]
    [int] $maximumParallelJobs = [Math]::Max(1, [Math]::Min(8, [Environment]::ProcessorCount - 1))
)
$MinimumSdkVersion = "11.0.100" # Minimum Required .NET SDK (must not be a pre-release)

$ErrorActionPreference = "Stop"

# This script builds the docfx projects concurrently using ForEach-Object -Parallel, which was
# introduced in PowerShell 7. Windows PowerShell 5.1 fails with a confusing parameter binding
# error, so check for it up front and explain what is needed.
if ($PSVersionTable.PSVersion.Major -lt 7) {
    throw "PowerShell 7 or higher is required to build the API docs (found $($PSVersionTable.PSVersion)). Run this script with 'pwsh' instead of 'powershell'."
}

# Check the .NET SDK version up front, regardless of which build steps are enabled. The API metadata
# step compiles the source with the SDK's MSBuild, and the source uses a C# language version that
# older SDKs do not support, which otherwise fails with confusing compiler errors.
$SdkVersion = ((& dotnet --version) | Out-String).Trim()
if ($LASTEXITCODE -ne 0) {
    throw "dotnet command was not found. Please install .NET $MinimumSdkVersion or higher SDK and make sure it is in your PATH."
}
$ReleaseVersion = if ($SdkVersion.Contains('-')) { "$SdkVersion".Substring(0, "$SdkVersion".IndexOf('-')) } else { $SdkVersion }
if ([version]$ReleaseVersion -lt ([version]$MinimumSdkVersion)) {
    throw "Minimum .NET SDK $MinimumSdkVersion required. Current SDK version is $ReleaseVersion. Please install the required SDK before running the command."
}

# if the base URL is the lucene live site default value we also need to include the version
if ($BaseUrl -eq 'https://lucenenet.apache.org/docs/') {
    $BaseUrl += $LuceneNetVersion
}
$BaseUrl = $BaseUrl.TrimEnd('/') # Remove any trailing slash
Write-Host "Base URL for xref map set to $BaseUrl"

# Generate the Git tag for the current version
$VCSLabel = 'Lucene.Net_' + $LuceneNetVersion.Replace('.', '_').Replace('-', '_')

# set env vars that will be replaced in Markdown
$env:LuceneNetVersion = $LuceneNetVersion
$env:LuceneNetReleaseTag = $VCSLabel

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$PSScriptFilePath = (Get-Item $MyInvocation.MyCommand.Path).FullName
$RepoRoot = (get-item $PSScriptFilePath).Directory.Parent.Parent.FullName;
$ApiDocsFolder = Join-Path -Path $RepoRoot -ChildPath "websites\apidocs";
$SolutionFile = Join-Path -Path $RepoRoot -ChildPath "Lucene.Net.sln";
$CliIndexPath = Join-Path -Path $RepoRoot -ChildPath "src\dotnet\tools\lucene-cli\docs\index.md";
$TocPath1 = Join-Path -Path $ApiDocsFolder -ChildPath "toc.yml"
$TocPath2 = Join-Path -Path $ApiDocsFolder -ChildPath "toc\toc.yml"
$BreadcrumbPath = Join-Path -Path $ApiDocsFolder -ChildPath "docfx.global.subsite.json"

# install docfx tool
Write-Host "Restoring docfx tool..."
$PreviousLocation = Get-Location
Set-Location $RepoRoot
try {
    dotnet tool restore
} finally {
    Set-Location $PreviousLocation
}

# delete anything that already exists
if ($Clean) {
    Write-Host "Cleaning..."
    Remove-Item (Join-Path -Path $ApiDocsFolder "_site\*") -recurse -force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path -Path $ApiDocsFolder "_site") -force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path -Path $ApiDocsFolder "obj\*") -recurse -force -ErrorAction SilentlyContinue
    Remove-Item (Join-Path -Path $ApiDocsFolder "obj") -force -ErrorAction SilentlyContinue
}

# Build our custom docfx tools

if ($DisablePlugins -eq $false) {
    $pluginProject = (Join-Path -Path $RepoRoot "src/docs/LuceneDocsPlugins/LuceneDocsPlugins.csproj")
    $PluginsFolder = (Join-Path -Path $ApiDocsFolder "Templates/LuceneTemplate/plugins")

    New-Item $PluginsFolder -type directory -force
    # This will restore, build, and copy all files (including dependencies) to the output folder
    & dotnet publish "$pluginProject" --configuration Release --output "$PluginsFolder" --verbosity normal

    if (-not $?) {throw "Failed to build plugin project"}
}

# update the docjx.global.json file based
$DocFxGlobalJson = Join-Path -Path $ApiDocsFolder "docfx.global.json"
$DocFxJsonContent = Get-Content $DocFxGlobalJson | ConvertFrom-Json
$DocFxJsonContent._appFooter = "Copyright &copy; $((Get-Date).Year) The Apache Software Foundation, Licensed under the <a href='http://www.apache.org/licenses/LICENSE-2.0' target='_blank'>Apache License, Version 2.0</a><br/> <small>Apache Lucene.Net, Lucene.Net, Apache, the Apache feather logo, and the Apache Lucene.Net project logo are trademarks of The Apache Software Foundation. <br/>All other marks mentioned may be trademarks or registered trademarks of their respective owners.</small>"
$DocFxJsonContent._appTitle = "Apache Lucene.NET $LuceneNetVersion Documentation"
$DocFxJsonContent._luceneNetRel = $BaseUrl + "/"
#$DocFxJsonContent._gitContribute.branch = "docs/$LuceneNetVersion"
$DocFxJsonContent | ConvertTo-Json -depth 100 | Set-Content $DocFxGlobalJson

# NOTE: The order of these depends on if one of the projects requires the xref map of another, normally all require the core xref map
# Some might also be duplicated; this is intentional - do not remove duplicates!
# This is because of circular dependencies between projects' xref maps.
$DocFxJsonMeta = @(
    "docfx.codecs.json",
    "docfx.core.json",
    "docfx.analysis-common.json",
    "docfx.analysis-kuromoji.json",
    "docfx.analysis-morfologik.json",
    "docfx.analysis-opennlp.json",
    "docfx.analysis-phonetic.json",
    "docfx.analysis-smartcn.json",
    "docfx.analysis-stempel.json",
    "docfx.benchmark.json",
    "docfx.classification.json",
    "docfx.expressions.json",
    "docfx.facet.json",
    "docfx.grouping.json",
    "docfx.icu.json",
    "docfx.highlighter.json",
    "docfx.join.json",
    "docfx.memory.json",
    "docfx.misc.json",
    "docfx.queries.json",
    "docfx.queryparser.json",
    "docfx.replicator.json",
    "docfx.sandbox.json",
    "docfx.spatial.json",
    "docfx.suggest.json",
    "docfx.test-framework.json",
    "docfx.demo.json",
    # intentional duplicates
    "docfx.icu.json",
    "docfx.memory.json",
    "docfx.codecs.json",
    "docfx.core.json"
)
$DocFxJsonSite = Join-Path -Path $ApiDocsFolder "docfx.site.json"

if ($? -and $DisableMetaData -eq $false) {
    # Restore the whole solution once up front so that each `docfx metadata` invocation below can be
    # passed --noRestore. Otherwise docfx runs a NuGet restore for every project it inspects, which
    # repeats the same restore work ~30 times (once per config in $DocFxJsonMeta).
    # NOTE: This intentionally restores all target frameworks rather than only the one docfx uses, so
    # that each project's obj/project.assets.json is left usable for `dotnet build --no-restore` of
    # any target framework afterward.
    Write-Host "Restoring $SolutionFile for API metadata..."
    $PreviousLocation = Get-Location
    Set-Location $RepoRoot
    try {
        & dotnet restore "$SolutionFile"
        if (-not $?) { throw "Failed to restore $SolutionFile" }
    } finally {
        Set-Location $PreviousLocation
    }

    # Metadata generation has no cross-project dependencies (unlike the build step below, which
    # consumes other projects' xref maps), and each config writes to its own obj/docfx/api/<name>
    # folder. That makes it safe to run these concurrently. The duplicates in $DocFxJsonMeta only
    # exist to work around circular xref maps during the build, so we de-duplicate here.
    $MetaProjects = $DocFxJsonMeta | Select-Object -Unique

    Write-Host "Building api metadata for $($MetaProjects.Count) projects (up to $maximumParallelJobs at a time)..."

    $MetaResults = $MetaProjects | ForEach-Object -ThrottleLimit $maximumParallelJobs -Parallel {
        $proj = $_
        $projFile = Join-Path -Path $using:ApiDocsFolder $proj
        $DocFxLog = Join-Path -Path $using:ApiDocsFolder "obj\${proj}.meta.log"

        # Each runspace has its own current directory, so this does not race with the other jobs.
        Set-Location $using:RepoRoot

        Write-Host "Building api metadata for $projFile..."
        # Capture docfx's console output rather than letting it flow into this block's output
        # stream, which is reserved for the result object below, then echo it via Write-Host.
        $output = & dotnet tool run docfx metadata $projFile --log "$DocFxLog" --logLevel $using:LogLevel --noRestore 2>&1
        $exitCode = $LASTEXITCODE
        Write-Host ($output | Out-String)

        [pscustomobject]@{ Project = $proj; ExitCode = $exitCode }
    }

    $FailedMeta = @($MetaResults | Where-Object { $_.ExitCode -ne 0 })
    if ($FailedMeta.Count -gt 0) {
        throw "Failed to build api metadata for: $(($FailedMeta | ForEach-Object { $_.Project }) -join ', ')"
    }
}

if ($? -and $DisableBuild -eq $false) {
    # Update the lucene-cli docs `--version` argument to match the current version.
    # This is to strike a balance between having the file have a real version number in source control
    # and not having to remember to update the version in that file every time we release.
    # Do not commit this change to the file unless you are doing a real version release.
    (Get-Content -Path $CliIndexPath -Raw) -Replace '(?<=--version\s)\d+?\.\d+?\.\d+?(?:\.\d+?)?(?:-\w+)?', $LuceneNetVersion | Set-Content -Path $CliIndexPath

    # Update our TOC to the latest LuceneNetVersion
    (Get-Content -Path $TocPath1 -Raw) -Replace '(?<=lucenenet\.apache\.org\/docs\/)\d+?\.\d+?\.\d+?(?:\.\d+?)?(?:-\w+)?', $LuceneNetVersion | Set-Content -Path $TocPath1
    (Get-Content -Path $TocPath2 -Raw) -Replace '(?<=lucenenet\.apache\.org\/docs\/)\d+?\.\d+?\.\d+?(?:\.\d+?)?(?:-\w+)?', $LuceneNetVersion | Set-Content -Path $TocPath2

    # Update the API link to the latest LuceneNetVersion
    # Note we don't update _rel because that is used for styles and js
    (Get-Content -Path $BreadcrumbPath -Raw) -Replace '(?<="_api":\s*?"https?\:\/\/lucenenet\.apache\.org\/docs\/)\d+?\.\d+?\.\d+?(?:\.\d+?)?(?:-\w+)?', $LuceneNetVersion | Set-Content -Path $BreadcrumbPath

    # Update the CLI link to the latest LuceneNetVersion
    (Get-Content -Path $BreadcrumbPath -Raw) -Replace '(?<="_navCliHref":\s*?"https?\:\/\/lucenenet\.apache\.org\/docs\/)\d+?\.\d+?\.\d+?(?:\.\d+?)?(?:-\w+)?', $LuceneNetVersion | Set-Content -Path $BreadcrumbPath

    # Unlike metadata generation, the build step DOES have cross-project dependencies: each config
    # consumes the xrefmap.yml produced by the projects listed in its "xref" section. So the configs
    # are grouped into waves that are run one after another, while the members of a single wave -
    # which do not depend on each other - are built concurrently.
    #
    # The waves below preserve the ordering the serial build relied on:
    #   1. codecs/core/analysis-common have circular xref maps between them, so they are built in the
    #      original order, one at a time, and core/codecs are rebuilt in the last wave to pick up the
    #      xref maps that did not exist yet on their first pass (the "intentional duplicates").
    #   2. icu must precede highlighter, and queryparser/analysis-common must precede demo.
    #   3. grouping must precede join, and queryparser must precede memory.
    #   4. icu and highlighter have circular xref maps, so icu is rebuilt in the last waves to pick up
    #      the highlighter xref map.
    $DocFxBuildWaves = @(
        , @("docfx.codecs.json")
        , @("docfx.core.json")
        , @("docfx.analysis-common.json")
        , @(
            "docfx.analysis-kuromoji.json",
            "docfx.analysis-morfologik.json",
            "docfx.analysis-opennlp.json",
            "docfx.analysis-phonetic.json",
            "docfx.analysis-smartcn.json",
            "docfx.analysis-stempel.json",
            "docfx.benchmark.json",
            "docfx.classification.json",
            "docfx.expressions.json",
            "docfx.facet.json",
            "docfx.grouping.json",
            "docfx.icu.json",
            "docfx.misc.json",
            "docfx.queries.json",
            "docfx.queryparser.json",
            "docfx.replicator.json",
            "docfx.sandbox.json",
            "docfx.spatial.json",
            "docfx.suggest.json",
            "docfx.test-framework.json"
        )
        , @("docfx.highlighter.json", "docfx.demo.json", "docfx.join.json", "docfx.memory.json")
        # intentional duplicates - see note above
        , @("docfx.icu.json", "docfx.codecs.json")
        , @("docfx.core.json")
    )

    foreach ($wave in $DocFxBuildWaves) {
        $BuildResults = $wave | ForEach-Object -ThrottleLimit $maximumParallelJobs -Parallel {
            $proj = $_
            $projFile = Join-Path -Path $using:ApiDocsFolder $proj
            $DocFxLog = Join-Path -Path $using:ApiDocsFolder "obj\${proj}.build.log"

            # Each runspace has its own current directory, so this does not race with the other jobs.
            Set-Location $using:RepoRoot

            Write-Host "Building site output for $projFile..."
            # Capture docfx's console output rather than letting it flow into this block's output
            # stream, which is reserved for the result object below, then echo it via Write-Host.
            $output = & dotnet tool run docfx build $projFile --log "$DocFxLog" --logLevel $using:LogLevel --debug --maxParallelism 1 2>&1
            $exitCode = $LASTEXITCODE
            Write-Host ($output | Out-String)

            if ($exitCode -eq 0) {
                # Add the baseUrl to the output xrefmap, see https://github.com/dotnet/docfx/issues/2346#issuecomment-356054027
                $projFileJson = Get-Content $projFile | ConvertFrom-Json
                $projBuildDest = $projFileJson.build.dest
                $buildOutputFolder = Join-Path -Path ((Get-Item $projFile).DirectoryName) $projBuildDest
                $xrefFile = Join-Path $buildOutputFolder "xrefmap.yml"
                $xrefMap = Get-Content $xrefFile -Raw
                $xrefMap = $xrefMap.Replace("### YamlMime:XRefMap", "").Trim()
                $projBaseUrl = $using:BaseUrl + $projBuildDest.Substring(5, $projBuildDest.Length - 5) # trim the _site part of the string
                $xrefMap = "### YamlMime:XRefMap" + [Environment]::NewLine + "baseUrl: " + $projBaseUrl + "/" + [Environment]::NewLine + $xrefMap
                Set-Content -Path $xrefFile -Value $xrefMap
            }

            [pscustomobject]@{ Project = $proj; ExitCode = $exitCode }
        }

        $FailedBuild = @($BuildResults | Where-Object { $_.ExitCode -ne 0 })
        if ($FailedBuild.Count -gt 0) {
            throw "Failed to build site output for: $(($FailedBuild | ForEach-Object { $_.Project }) -join ', ')"
        }
    }
}

if ($?) {
    $DocFxLog = Join-Path -Path $ApiDocsFolder "obj\docfx.site.json.log"

    $PreviousLocation = Get-Location
    Set-Location $RepoRoot
    try {
        if ($ServeDocs -eq $false) {

            # build the output
            Write-Host "Building docs..."
            & dotnet tool run docfx $DocFxJsonSite --log "$DocFxLog" --logLevel $LogLevel --debug --maxParallelism 1
        }
        else {
            # build + serve (for testing)
            Write-Host "starting website..."
            & dotnet tool run docfx $DocFxJsonSite --log "$DocFxLog" --logLevel $LogLevel --serve --port $StagingPort --debug --maxParallelism 1
        }
    } finally {
        Set-Location $PreviousLocation
    }
}

# need to create one for each site
# and then many of these params can be excluded from the json file

# .\docfx.exe ..\..\docfx.core.json --globalMetadataFiles docfx.global.json --output _TEST --serve --force --loglevel Warning
# docfx.exe --output TARGET --globalMetadataFiles docfx.global.json Warning
