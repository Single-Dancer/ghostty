#!/usr/bin/env nu

# Build the macOS Ghostty app using xcodebuild with a clean environment
# to avoid Nix shell interference (NIX_LDFLAGS, NIX_CFLAGS_COMPILE, etc.).

def main [
    --scheme: string = "Ghostty"       # Xcode scheme (Ghostty, DockTilePlugin)
    --configuration: string = "Debug"  # Build configuration (Debug, Release, ReleaseLocal)
    --action: string = "build"         # xcodebuild action (build, test, clean, etc.)
    --build-dir: path                  # Product directory (defaults to macos/build)
    --derived-data: path               # Isolate Xcode intermediates and package checkouts
    --result-bundle: path              # Save the Xcode result in a new .xcresult bundle
    --test-suites: string              # Comma-separated GhosttyTests suite names
    --destination: string              # Xcode destination specifier
    --locked-packages                  # Use resolved Swift packages without updating
    ...settings: string                # Additional xcodebuild KEY=VALUE settings
] {
    let project = ($env.FILE_PWD | path join "Ghostty.xcodeproj")
    let products = if $build_dir == null {
        $env.FILE_PWD | path join "build"
    } else {
        $build_dir | path expand
    }
    mut options = []
    if $derived_data != null {
        $options = $options ++ [-derivedDataPath ($derived_data | path expand)]
    }
    if $destination != null {
        $options = $options ++ [-destination $destination]
    }
    if $locked_packages {
        $options = $options ++ [-disableAutomaticPackageResolution -skipPackageUpdates]
    }
    if $result_bundle != null {
        $options = $options ++ [-resultBundlePath ($result_bundle | path expand)]
    }
    if $test_suites != null {
        if $action != "test" {
            error make {msg: "--test-suites requires --action test"}
        }
        for suite in ($test_suites | split row ",") {
            if $suite !~ '^\w+$' {
                error make {msg: "Pass comma-separated GhosttyTests suite names"}
            }
            $options = $options ++ [$"-only-testing:GhosttyTests/($suite)"]
        }
    }

    # Skip UI tests for CLI-based invocations because it requires
    # special permissions.
    let skip_testing = if $action == "test" {
        [-skip-testing GhosttyUITests]
    } else {
        []
    }

    # Keep an explicitly selected Xcode when the system uses Command Line Tools.
    let developer_dir = if "DEVELOPER_DIR" in $env {
        [$"DEVELOPER_DIR=($env.DEVELOPER_DIR)"]
    } else {
        []
    }

    (^env -i
        $"HOME=($env.HOME)"
        "PATH=/usr/bin:/bin:/usr/sbin:/sbin"
        ...$developer_dir
        xcodebuild
        -project $project
        -scheme $scheme
        -configuration $configuration
        $"SYMROOT=($products)"
        ...$settings
        ...$options
        ...$skip_testing
        $action)
}
