#!/usr/bin/env bash
# Git Worktree Manager - A tool to manage Git worktrees with ease

set -e

# Color codes
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

# Unicode symbols
CHECK="✓"
CROSS="✗"
STAR="★"
ARROW="▸"
INFO="ℹ️"
WARNING="⚠️"

# Global state — set by detect_mode(), not at load time
MODE=""           # "single" | "multi"
PROJECT_DIR=""    # single-mode: git repo root
CONTAINER_DIR=""  # multi-mode: container folder holding sub-repos
PROJECT_NAME=""
WORKTREE_PARENT=""
RELATIVE_PATH=""
USE_CURSOR=false
CURRENT_DIR=$(pwd)
SUB_REPOS=()      # multi-mode: absolute paths to each sub-repo

# ---------------------------------------------------------------------------
# Help
# ---------------------------------------------------------------------------

show_help() {
    echo -e "${BLUE}${BOLD}=== Git Worktree Manager ===${RESET}"
    echo
    echo -e "${CYAN}Usage:${RESET} ${YELLOW}worktree <command> [options]${RESET}"
    echo
    echo -e "${CYAN}Commands:${RESET}"
    echo -e "  ${GREEN}add <name>${RESET}          Create a new worktree (or feature in multi-repo mode)"
    echo -e "  ${GREEN}list${RESET}                List all worktrees / features"
    echo -e "  ${GREEN}remove <name>${RESET}       Remove a specific worktree or feature"
    echo -e "  ${GREEN}remove-all${RESET}          Remove all worktrees / features (with confirmation)"
    echo
    echo -e "${CYAN}Global options:${RESET}"
    echo -e "  ${YELLOW}--cursor${RESET}            Use Cursor instead of VS Code"
    echo -e "  ${YELLOW}--single${RESET}            Force single-repo mode (skip multi-repo detection)"
    echo -e "  ${YELLOW}--multi${RESET}             Force multi-repo mode even when inside a git repo"
    echo
    echo -e "${CYAN}Add options:${RESET}"
    echo -e "  ${YELLOW}--skip-node-modules${RESET}        Don't copy node_modules"
    echo -e "  ${YELLOW}--only <r1>[,<r2>...]${RESET}     Only create worktree for these sub-repos (multi)"
    echo -e "  ${YELLOW}--except <r1>[,<r2>...]${RESET}   Skip these sub-repos (multi)"
    echo -e "  ${YELLOW}--keep-partial${RESET}             Keep partial state if creation fails (multi)"
    echo
    echo -e "${CYAN}Remove options:${RESET}"
    echo -e "  ${YELLOW}--repo <sub-repo>${RESET}   Remove only one sub-repo's worktree from a feature (multi)"
    echo -e "  Shorthand: ${YELLOW}worktree remove <feature>/<sub-repo>${RESET}"
    echo
    echo -e "${CYAN}Single-repo mode — when run from inside a git repo:${RESET}"
    echo -e "  • Creates worktree at ${BOLD}../project-worktrees/<name>${RESET}"
    echo -e "  • Copies .env and config directories"
    echo -e "  • Copies node_modules from current directory"
    echo -e "  • Opens editor at same relative path"
    echo
    echo -e "${CYAN}Multi-repo mode — when run from a container folder with sub-repos:${RESET}"
    echo -e "  • Creates worktrees for ALL sub-repos under ${BOLD}../container-worktrees/<feature>/<sub-repo>${RESET}"
    echo -e "  • Uses the same branch name across all sub-repos"
    echo -e "  • Rolls back on failure by default (use --keep-partial to override)"
    echo
    echo -e "${CYAN}Examples:${RESET}"
    echo -e "  ${YELLOW}worktree add my-feature${RESET}                        # single or multi"
    echo -e "  ${YELLOW}worktree add my-feature --only frontend,backend${RESET} # multi: subset of repos"
    echo -e "  ${YELLOW}worktree add my-feature --cursor${RESET}               # open in Cursor"
    echo -e "  ${YELLOW}worktree remove my-feature${RESET}                     # remove all repos in feature"
    echo -e "  ${YELLOW}worktree remove my-feature --repo frontend${RESET}     # remove only frontend"
    echo -e "  ${YELLOW}worktree remove my-feature/frontend${RESET}            # shorthand for above"
    echo -e "  ${YELLOW}worktree list${RESET}                                  # list all (★ = current)"
    echo -e "  ${YELLOW}worktree remove-all${RESET}                            # remove everything"
    echo
    echo -e "${CYAN}💡 Tip:${RESET} The 'list' command shows which worktree you're in with a ★ marker."
}

# ---------------------------------------------------------------------------
# Validation helpers
# ---------------------------------------------------------------------------

validate_feature_name() {
    local name="$1"
    if [[ -z "$name" ]]; then
        echo -e "${RED}${CROSS} Error: Feature name cannot be empty${RESET}"
        return 1
    fi
    if [[ "$name" == -* ]]; then
        echo -e "${RED}${CROSS} Error: Feature name cannot start with '-'${RESET}"
        return 1
    fi
    if [[ "$name" == *..* ]]; then
        echo -e "${RED}${CROSS} Error: Feature name cannot contain '..'${RESET}"
        return 1
    fi
    if [[ "$name" == */* ]]; then
        echo -e "${RED}${CROSS} Error: Feature name cannot contain '/' (use --repo for sub-repo targeting)${RESET}"
        return 1
    fi
    if [[ "$name" =~ [^a-zA-Z0-9._-] ]]; then
        echo -e "${RED}${CROSS} Error: Feature name '${name}' contains invalid characters (allowed: a-z A-Z 0-9 . _ -)${RESET}"
        return 1
    fi
}

check_container_safety() {
    local path="$1"
    local real_path
    real_path=$(cd "$path" && pwd -P 2>/dev/null) || real_path="$path"

    if [[ "$real_path" == "/" ]]; then
        echo -e "${RED}${CROSS} Error: Refusing to use root '/' as a container${RESET}"
        exit 1
    fi
    local home_real
    home_real=$(cd "$HOME" && pwd -P 2>/dev/null) || home_real="$HOME"
    if [[ "$real_path" == "$home_real" ]]; then
        echo -e "${RED}${CROSS} Error: Refusing to use home directory as a container${RESET}"
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# Sub-repo discovery
# ---------------------------------------------------------------------------

discover_sub_repos() {
    local container="$1"

    for dir in "$container"/*/; do
        [[ -d "$dir" ]] || continue
        local name
        name=$(basename "${dir%/}")
        # Skip hidden directories
        [[ "$name" == .* ]] && continue
        # Skip symlinks
        [[ -L "${dir%/}" ]] && continue

        # Check if this directory is the root of a git repo
        local toplevel
        toplevel=$(git -C "${dir%/}" rev-parse --show-toplevel 2>/dev/null) || continue

        # Must be the repo root, not a subdirectory inside a larger repo
        local dir_abs toplevel_abs
        dir_abs=$(cd "${dir%/}" && pwd -P 2>/dev/null) || continue
        toplevel_abs=$(cd "$toplevel" && pwd -P 2>/dev/null) || continue
        [[ "$dir_abs" == "$toplevel_abs" ]] || continue

        echo "${dir%/}"
    done
}

# ---------------------------------------------------------------------------
# Mode detection — sets all global state
# ---------------------------------------------------------------------------

detect_mode() {
    local force_single="$1"
    local force_multi="$2"

    # Attempt single-repo detection
    local git_root
    git_root=$(git rev-parse --show-toplevel 2>/dev/null) || git_root=""

    if [[ -n "$git_root" && "$force_multi" != true ]]; then
        MODE="single"
        PROJECT_DIR="$git_root"
        PROJECT_NAME=$(basename "$PROJECT_DIR")
        WORKTREE_PARENT="${PROJECT_DIR}-worktrees"

        # Compute RELATIVE_PATH
        if [[ "$CURRENT_DIR" == "$PROJECT_DIR" ]]; then
            RELATIVE_PATH=""
        elif [[ "$CURRENT_DIR" == "$PROJECT_DIR"/* ]]; then
            RELATIVE_PATH="${CURRENT_DIR#$PROJECT_DIR/}"
        fi
        return 0
    fi

    # Multi-repo mode
    local container="$CURRENT_DIR"
    check_container_safety "$container"

    local repos=()
    while IFS= read -r repo; do
        [[ -n "$repo" ]] && repos+=("$repo")
    done < <(discover_sub_repos "$container")

    if [[ ${#repos[@]} -eq 0 ]]; then
        if [[ -n "$git_root" ]]; then
            echo -e "${RED}${CROSS} Error: --multi was requested but no git sub-repos found in ${container}${RESET}"
        else
            echo -e "${RED}${CROSS} Error: Not inside a Git repository and no git sub-repos found in ${container}${RESET}"
            echo -e "   ${YELLOW}Run from inside a git repo, or from a folder containing git repos${RESET}"
        fi
        exit 1
    fi

    # --single is only valid when actually inside a git repo
    if [[ "$force_single" == true ]]; then
        echo -e "${RED}${CROSS} Error: --single requires running from inside a git repository${RESET}"
        exit 1
    fi

    MODE="multi"
    CONTAINER_DIR="$container"
    PROJECT_NAME=$(basename "$CONTAINER_DIR")
    WORKTREE_PARENT="${CONTAINER_DIR}-worktrees"
    SUB_REPOS=("${repos[@]}")

    # RELATIVE_PATH in multi-mode: check if CWD is inside one of the sub-repos
    RELATIVE_PATH=""
    for repo in "${SUB_REPOS[@]}"; do
        local repo_abs
        repo_abs=$(cd "$repo" && pwd -P 2>/dev/null) || continue
        local cwd_abs
        cwd_abs=$(cd "$CURRENT_DIR" && pwd -P 2>/dev/null) || continue
        if [[ "$cwd_abs" == "$repo_abs/"* ]]; then
            local repo_name
            repo_name=$(basename "$repo")
            RELATIVE_PATH="${repo_name}/${cwd_abs#$repo_abs/}"
            break
        fi
    done
}

# ---------------------------------------------------------------------------
# Branch helpers
# ---------------------------------------------------------------------------

branch_exists() {
    local branch_name="$1"
    local repo="${2:-$PROJECT_DIR}"
    git -C "$repo" show-ref --verify --quiet "refs/heads/${branch_name}" 2>/dev/null || \
    git -C "$repo" show-ref --verify --quiet "refs/remotes/origin/${branch_name}" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Multi-repo safety helpers
# ---------------------------------------------------------------------------

check_git_user_consistency() {
    local repos=("$@")
    local first_email="" first_name=""
    local email_mismatch=false

    for repo in "${repos[@]}"; do
        local email
        email=$(git -C "$repo" config user.email 2>/dev/null || echo "")
        if [[ -z "$first_email" ]]; then
            first_email="$email"
        elif [[ "$email" != "$first_email" ]]; then
            email_mismatch=true
            break
        fi
    done

    if [[ "$email_mismatch" == true ]]; then
        echo -e "${YELLOW}${WARNING} Warning: git user.email differs across sub-repos. Each commit will use its own repo's identity.${RESET}"
    fi
}

validate_repo_filter() {
    local filter="$1"
    local -a known_names=()
    for repo in "${SUB_REPOS[@]}"; do
        known_names+=("$(basename "$repo")")
    done

    IFS=',' read -ra filter_names <<< "$filter"
    for name in "${filter_names[@]}"; do
        local found=false
        for kn in "${known_names[@]}"; do
            [[ "$kn" == "$name" ]] && found=true && break
        done
        if [[ "$found" == false ]]; then
            echo -e "${RED}${CROSS} Error: Sub-repo '${name}' not found. Available: ${known_names[*]}${RESET}"
            return 1
        fi
    done
}

# ---------------------------------------------------------------------------
# List worktrees — single-repo mode (unchanged)
# ---------------------------------------------------------------------------

list_worktrees() {
    echo -e "${BLUE}${BOLD}=== Git Worktrees for ${PROJECT_NAME} ===${RESET}"
    echo

    local current_path
    current_path=$(pwd)
    local worktrees
    worktrees=$(git -C "$PROJECT_DIR" worktree list)

    if [[ -z "$worktrees" ]]; then
        echo -e "${YELLOW}No worktrees found${RESET}"
        return
    fi

    # Main repository
    while IFS= read -r line; do
        local path
        path=$(echo "$line" | awk '{print $1}')
        local branch
        branch=$(echo "$line" | grep -o '\[.*\]' | tr -d '[]')

        if [[ "$path" == "$PROJECT_DIR" ]]; then
            local marker="  "
            if [[ "$current_path" == "$path"* ]] && [[ "$current_path" != "$WORKTREE_PARENT"* ]]; then
                marker="${CYAN}${STAR}${RESET} ${BOLD}[current]${RESET}"
            fi
            echo -e "${marker} ${BOLD}[main repository]${RESET} → ${GREEN}${branch}${RESET}"
            echo -e "     Path: ${path}"
            echo
        fi
    done <<< "$worktrees"

    # Managed worktrees
    local has_managed=false
    while IFS= read -r line; do
        local path
        path=$(echo "$line" | awk '{print $1}')
        local branch
        branch=$(echo "$line" | grep -o '\[.*\]' | tr -d '[]')

        if [[ "$path" == "$WORKTREE_PARENT"* ]]; then
            if [[ "$has_managed" == false ]]; then
                echo -e "${CYAN}Worktrees:${RESET}"
                has_managed=true
            fi

            local name
            name=$(basename "$path")
            local marker="  "
            [[ "$current_path" == "$path"* ]] && marker="${CYAN}${STAR}${RESET} ${BOLD}[current]${RESET}"

            if [[ "$name" == "$branch" ]]; then
                echo -e "${marker} ${CYAN}${ARROW}${RESET} ${BOLD}${name}${RESET}"
            else
                echo -e "${marker} ${CYAN}${ARROW}${RESET} ${BOLD}${name}${RESET} → ${GREEN}${branch}${RESET}"
            fi
            echo -e "       ${path}"
        fi
    done <<< "$worktrees"
}

# ---------------------------------------------------------------------------
# List features — multi-repo mode
# ---------------------------------------------------------------------------

list_features_multi() {
    echo -e "${BLUE}${BOLD}=== Git Worktrees for ${PROJECT_NAME} (multi-repo) ===${RESET}"
    echo

    echo -e "${CYAN}Repositories:${RESET}"
    for repo in "${SUB_REPOS[@]}"; do
        local repo_name
        repo_name=$(basename "$repo")
        local branch
        branch=$(git -C "$repo" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "?")
        echo -e "  ${CYAN}${ARROW}${RESET} ${BOLD}${repo_name}${RESET} → ${GREEN}${branch}${RESET}"
        echo -e "       ${repo}"
    done
    echo

    if [[ ! -d "$WORKTREE_PARENT" ]]; then
        echo -e "${YELLOW}No features yet — run 'worktree add <name>' to create one${RESET}"
        return
    fi

    local current_path
    current_path=$(pwd)
    local has_features=false

    echo -e "${CYAN}Features:${RESET}"

    for feature_dir in "${WORKTREE_PARENT}"/*/; do
        [[ -d "$feature_dir" ]] || continue
        local feature_name
        feature_name=$(basename "${feature_dir%/}")
        has_features=true

        local marker="  "
        [[ "$current_path" == "${feature_dir%/}"* ]] && marker="${CYAN}${STAR}${RESET} ${BOLD}[current]${RESET}"

        echo -e "${marker} ${CYAN}${ARROW}${RESET} ${BOLD}${feature_name}${RESET}"

        # Collect sub-dirs for connector logic
        local sub_dirs=()
        for sub_dir in "${feature_dir%/}"/*/; do
            [[ -d "$sub_dir" ]] && sub_dirs+=("${sub_dir%/}")
        done

        local total=${#sub_dirs[@]}
        for ((j = 0; j < total; j++)); do
            local sub_dir="${sub_dirs[$j]}"
            local sub_name
            sub_name=$(basename "$sub_dir")
            local branch
            branch=$(git -C "$sub_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "?")

            local connector="├──"
            [[ $((j + 1)) -eq $total ]] && connector="└──"

            local sub_marker=""
            [[ "$current_path" == "$sub_dir"* ]] && sub_marker=" ${CYAN}(★ current)${RESET}"

            echo -e "      ${connector} ${sub_name} → ${GREEN}${branch}${RESET}${sub_marker}"
        done
    done

    if [[ "$has_features" == false ]]; then
        echo -e "  ${YELLOW}No features created yet${RESET}"
    fi
}

# ---------------------------------------------------------------------------
# Remove worktree — single-repo mode (unchanged)
# ---------------------------------------------------------------------------

remove_worktree() {
    local name=$1

    if [[ -z "$name" ]]; then
        echo -e "${RED}${CROSS} Error: Please specify which worktree to remove${RESET}"
        echo -e "   ${YELLOW}Usage: worktree remove <worktree-name>${RESET}"
        exit 1
    fi

    local worktree_path="${WORKTREE_PARENT}/${name}"

    if [[ ! -d "$worktree_path" ]]; then
        echo -e "${RED}${CROSS} Error: Worktree '${name}' not found at ${worktree_path}${RESET}"
        exit 1
    fi

    echo -e "${YELLOW}${BOLD}=== Removing worktree '${name}' ===${RESET}"

    if git -C "$PROJECT_DIR" worktree remove "$worktree_path" --force 2>/dev/null; then
        echo -e "${GREEN}${CHECK} Worktree '${name}' removed successfully${RESET}"
    else
        echo -e "${RED}${CROSS} Failed to remove worktree. It might have uncommitted changes.${RESET}"
        echo -e "   ${YELLOW}Use 'cd ${worktree_path}' to check and commit/stash changes.${RESET}"
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# Remove feature — multi-repo mode (entire feature)
# ---------------------------------------------------------------------------

remove_feature_multi() {
    local feature_name="$1"
    local feature_path="${WORKTREE_PARENT}/${feature_name}"

    if [[ ! -d "$feature_path" ]]; then
        echo -e "${RED}${CROSS} Error: Feature '${feature_name}' not found at ${feature_path}${RESET}"
        exit 1
    fi

    echo -e "${YELLOW}${BOLD}=== Removing feature '${feature_name}' ===${RESET}"

    local any_failed=false

    for sub_dir in "${feature_path}"/*/; do
        [[ -d "$sub_dir" ]] || continue
        local sub_name
        sub_name=$(basename "${sub_dir%/}")
        local source_repo="${CONTAINER_DIR}/${sub_name}"

        echo -n "  Removing ${sub_name}..."
        if [[ -d "$source_repo" ]] && git -C "$source_repo" worktree remove "${sub_dir%/}" --force 2>/dev/null; then
            echo -e "\r${GREEN}  ${CHECK} Removed ${sub_name}${RESET}              "
        else
            echo -e "\r${YELLOW}  ${WARNING} Could not cleanly remove ${sub_name} (may have uncommitted changes)${RESET}"
            any_failed=true
        fi
    done

    if [[ "$any_failed" == false ]]; then
        rm -rf "$feature_path"
        echo -e "${GREEN}${CHECK} Feature '${feature_name}' removed${RESET}"
    else
        echo -e "${YELLOW}${WARNING} Some sub-worktrees had issues. Feature directory kept at ${feature_path}${RESET}"
        echo -e "   ${YELLOW}Check uncommitted changes, then run 'worktree remove ${feature_name}' again${RESET}"
    fi
}

# ---------------------------------------------------------------------------
# Remove a single sub-repo's worktree within a feature — multi-repo mode
# ---------------------------------------------------------------------------

remove_sub_worktree() {
    local feature_name="$1"
    local repo_name="$2"
    local feature_path="${WORKTREE_PARENT}/${feature_name}"
    local sub_path="${feature_path}/${repo_name}"
    local source_repo="${CONTAINER_DIR}/${repo_name}"

    if [[ ! -d "$feature_path" ]]; then
        echo -e "${RED}${CROSS} Error: Feature '${feature_name}' not found at ${feature_path}${RESET}"
        exit 1
    fi

    if [[ ! -d "$sub_path" ]]; then
        echo -e "${RED}${CROSS} Error: Sub-repo worktree '${repo_name}' not found in feature '${feature_name}'${RESET}"
        echo -e "   ${YELLOW}Available: $(ls -1 "$feature_path" | tr '\n' ' ')${RESET}"
        exit 1
    fi

    echo -e "${YELLOW}${BOLD}=== Removing '${repo_name}' from feature '${feature_name}' ===${RESET}"

    if git -C "$source_repo" worktree remove "$sub_path" --force 2>/dev/null; then
        echo -e "${GREEN}${CHECK} Removed '${repo_name}' from feature '${feature_name}'${RESET}"

        # If no sub-repos remain, clean up the feature directory
        local remaining=()
        for d in "${feature_path}"/*/; do
            [[ -d "$d" ]] && remaining+=("$d")
        done
        if [[ ${#remaining[@]} -eq 0 ]]; then
            rm -rf "$feature_path"
            echo -e "${GREEN}${CHECK} Feature '${feature_name}' had no remaining sub-repos and was removed${RESET}"
        fi
    else
        echo -e "${RED}${CROSS} Failed to remove '${repo_name}' — it may have uncommitted changes${RESET}"
        echo -e "   ${YELLOW}cd ${sub_path}${RESET} to inspect, then retry"
        exit 1
    fi
}

# ---------------------------------------------------------------------------
# Remove all worktrees — single-repo mode (unchanged)
# ---------------------------------------------------------------------------

remove_all_worktrees() {
    local worktrees
    worktrees=$(git -C "$PROJECT_DIR" worktree list | grep "$WORKTREE_PARENT" | awk '{print $1}')

    if [[ -z "$worktrees" ]]; then
        echo -e "${YELLOW}${INFO} No worktrees found to remove${RESET}"
        return
    fi

    echo -e "${RED}${BOLD}=== Remove All Worktrees ===${RESET}"
    echo -e "${YELLOW}${WARNING} This will remove the following worktrees:${RESET}"

    while IFS= read -r path; do
        local name
        name=$(basename "$path")
        echo -e "  ${RED}${CROSS}${RESET} ${name}"
    done <<< "$worktrees"

    echo
    read -p "Are you sure you want to remove all worktrees? (y/N): " -n 1 -r
    echo

    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo -e "${RED}${CROSS} Cancelled${RESET}"
        return
    fi

    while IFS= read -r path; do
        local name
        name=$(basename "$path")
        echo -n "Removing ${name}..."
        if git -C "$PROJECT_DIR" worktree remove "$path" --force 2>/dev/null; then
            echo -e "\r${GREEN}${CHECK} Removed ${name}${RESET}              "
        else
            echo -e "\r${YELLOW}${WARNING} Failed to remove ${name} (might have uncommitted changes)${RESET}"
        fi
    done <<< "$worktrees"

    echo
    echo -e "${GREEN}${CHECK} All worktrees removed${RESET}"
}

# ---------------------------------------------------------------------------
# Remove all features — multi-repo mode
# ---------------------------------------------------------------------------

remove_all_worktrees_multi() {
    if [[ ! -d "$WORKTREE_PARENT" ]]; then
        echo -e "${YELLOW}${INFO} No features found to remove${RESET}"
        return
    fi

    local features=()
    for feature_dir in "${WORKTREE_PARENT}"/*/; do
        [[ -d "$feature_dir" ]] && features+=("${feature_dir%/}")
    done

    if [[ ${#features[@]} -eq 0 ]]; then
        echo -e "${YELLOW}${INFO} No features found to remove${RESET}"
        return
    fi

    echo -e "${RED}${BOLD}=== Remove All Features ===${RESET}"
    echo -e "${YELLOW}${WARNING} This will remove the following features:${RESET}"
    echo

    for feature_dir in "${features[@]}"; do
        local feature_name
        feature_name=$(basename "$feature_dir")
        echo -e "  ${RED}${CROSS}${RESET} ${BOLD}${feature_name}${RESET}"
        for sub_dir in "${feature_dir}"/*/; do
            [[ -d "$sub_dir" ]] || continue
            echo -e "       ${ARROW} $(basename "${sub_dir%/}")"
        done
    done

    echo
    read -p "Are you sure you want to remove all features? (y/N): " -n 1 -r
    echo

    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo -e "${RED}${CROSS} Cancelled${RESET}"
        return
    fi

    for feature_dir in "${features[@]}"; do
        local feature_name
        feature_name=$(basename "$feature_dir")
        remove_feature_multi "$feature_name"
    done

    echo
    echo -e "${GREEN}${CHECK} All features removed${RESET}"
}

# ---------------------------------------------------------------------------
# Copy helpers
# ---------------------------------------------------------------------------

copy_with_cow() {
    local src=$1
    local dest=$2

    if [[ "$OSTYPE" == "darwin"* ]]; then
        if /bin/cp -Rc "$src" "$dest" 2>/dev/null; then
            return 0
        fi
    fi
    cp -r "$src" "$dest"
}

# Copy root-level config files from a source directory to a destination directory.
# Preserves permissions on files (important for .env secrets).
_copy_config_files_from() {
    local src_root="$1"
    local dest_root="$2"
    local skip_node_modules="$3"
    local label="${4:-}"  # optional label prefix for output, e.g. "[frontend]"

    local files=(".env")
    local dirs=(".instrumental" ".agent_os" ".claude" ".cursor")

    for file in "${files[@]}"; do
        local src="${src_root}/${file}"
        [[ -f "$src" ]] || continue
        local prefix="${label:+${label} }"
        echo -n "  ${prefix}Copying ${file}..."
        cp -p "$src" "$dest_root/"
        echo -e "\r${GREEN}  ${CHECK} ${prefix}Copied ${file}${RESET}              "
    done

    for dir in "${dirs[@]}"; do
        local src="${src_root}/${dir}"
        [[ -d "$src" ]] || continue
        local prefix="${label:+${label} }"
        echo -n "  ${prefix}Copying ${dir}..."
        copy_with_cow "$src" "$dest_root/${dir}"
        echo -e "\r${GREEN}  ${CHECK} ${prefix}Copied ${dir}${RESET}              "
    done

    if [[ "$skip_node_modules" == true ]]; then
        [[ -n "$label" ]] && echo -e "${CYAN}  ${INFO} ${label} Skipping node_modules${RESET}" || \
            echo -e "${CYAN}  ${INFO} Skipping node_modules copy (run package manager in the worktree)${RESET}"
        return
    fi

    local node_modules_src="${src_root}/node_modules"
    [[ -d "$node_modules_src" ]] || return

    local prefix="${label:+${label} }"
    echo -n "  ${prefix}Copying node_modules (this may take a while...)..."
    local start_time
    start_time=$(date +%s)
    copy_with_cow "$node_modules_src" "${dest_root}/node_modules"
    local end_time
    end_time=$(date +%s)
    local elapsed=$((end_time - start_time))
    echo -e "\r${GREEN}  ${CHECK} ${prefix}Copied node_modules (${elapsed}s)${RESET}                                          "
}

# Single-mode config copy — called with the worktree path and skip flag
copy_config_files() {
    local worktree_path=$1
    local skip_node_modules=$2

    local files=(".env")
    local dirs=(".instrumental" ".agent_os" ".claude" ".cursor")

    for file in "${files[@]}"; do
        local src="${PROJECT_DIR}/${file}"
        if [[ -f "$src" ]]; then
            echo -n "Copying ${file}..."
            cp -p "$src" "$worktree_path/"
            echo -e "\r${GREEN}${CHECK} Copied ${file}${RESET}              "
        fi
    done

    for dir in "${dirs[@]}"; do
        local src="${PROJECT_DIR}/${dir}"
        if [[ -d "$src" ]]; then
            echo -n "Copying ${dir}..."
            copy_with_cow "$src" "$worktree_path/${dir}"
            echo -e "\r${GREEN}${CHECK} Copied ${dir}${RESET}              "
        fi
    done

    if [[ "$skip_node_modules" == true ]]; then
        echo -e "${CYAN}${INFO} Skipping node_modules copy (use package manager in the worktree)${RESET}"
        return
    fi

    local node_modules_src="${CURRENT_DIR}/node_modules"

    if [[ -d "$node_modules_src" ]]; then
        local node_modules_dest
        if [[ -n "$RELATIVE_PATH" ]]; then
            local dest_dir="${worktree_path}/${RELATIVE_PATH}"
            mkdir -p "$dest_dir"
            node_modules_dest="${dest_dir}/node_modules"
        else
            node_modules_dest="${worktree_path}/node_modules"
        fi

        echo -n "Copying node_modules from current directory (this may take a while...)..."
        local start_time
        start_time=$(date +%s)
        copy_with_cow "$node_modules_src" "$node_modules_dest"
        local end_time
        end_time=$(date +%s)
        local elapsed=$((end_time - start_time))
        echo -e "\r${GREEN}${CHECK} Copied node_modules (${elapsed}s)${RESET}                                          "
    else
        echo -e "${YELLOW}${WARNING} No node_modules found in current directory — run package manager in the worktree${RESET}"
    fi
}

# ---------------------------------------------------------------------------
# Create worktree — single-repo mode (unchanged behavior)
# ---------------------------------------------------------------------------

create_worktree() {
    local feature_name=$1
    local skip_node_modules=false

    shift
    for arg in "$@"; do
        case "$arg" in
            --skip-node-modules) skip_node_modules=true ;;
            --cursor) USE_CURSOR=true ;;
        esac
    done

    local worktree_path="${WORKTREE_PARENT}/${feature_name}"

    if [[ -d "$worktree_path" ]]; then
        echo -e "${RED}${CROSS} Error: Worktree '${feature_name}' already exists at ${worktree_path}${RESET}"
        echo -e "   ${YELLOW}To navigate to it: cd ${worktree_path}${RESET}"
        exit 1
    fi

    echo -e "${GREEN}${BOLD}=== Creating worktree '${feature_name}' ===${RESET}"

    mkdir -p "$WORKTREE_PARENT"

    if branch_exists "$feature_name"; then
        echo -e "${BLUE}🔍 Branch '${feature_name}' already exists. Creating worktree from existing branch...${RESET}"
        echo -n "Creating worktree..."
        if git -C "$PROJECT_DIR" worktree add "$worktree_path" "$feature_name" 2>/dev/null; then
            echo -e "\r${GREEN}${CHECK} Worktree created${RESET}              "
        else
            echo -e "\r${RED}${CROSS} Failed to create worktree${RESET}"
            exit 1
        fi
    else
        echo -n "Creating worktree..."
        if git -C "$PROJECT_DIR" worktree add -b "$feature_name" "$worktree_path" 2>/dev/null; then
            echo -e "\r${GREEN}${CHECK} Worktree created${RESET}              "
        else
            echo -e "\r${RED}${CROSS} Failed to create worktree${RESET}"
            exit 1
        fi
    fi

    copy_config_files "$worktree_path" "$skip_node_modules"

    if [[ "$USE_CURSOR" == true ]]; then
        open_in_cursor "$worktree_path"
    else
        open_in_vscode "$worktree_path"
    fi

    echo
    echo -e "${GREEN}${CHECK} Worktree '${feature_name}' created at:${RESET}"
    echo -e "   ${CYAN}${worktree_path}${RESET}"
    echo

    if [[ -n "$RELATIVE_PATH" ]]; then
        echo -e "${YELLOW}To navigate to your current location in the worktree, run:${RESET}"
        echo -e "   ${BOLD}cd ${worktree_path}/${RELATIVE_PATH}${RESET}"
    else
        echo -e "${YELLOW}To navigate to your new worktree, run:${RESET}"
        echo -e "   ${BOLD}cd ${worktree_path}${RESET}"
    fi
}

# ---------------------------------------------------------------------------
# Rollback helper for multi-mode
# ---------------------------------------------------------------------------

rollback_feature() {
    local feature_path="$1"
    shift
    local successful=("$@")  # entries of the form "worktree_path::source_repo"

    for entry in "${successful[@]}"; do
        local worktree_path="${entry%%::*}"
        local source_repo="${entry##*::}"
        local repo_name
        repo_name=$(basename "$worktree_path")
        echo -n "  Rolling back ${repo_name}..."
        git -C "$source_repo" worktree remove "$worktree_path" --force 2>/dev/null || true
        echo -e "\r${YELLOW}  ${WARNING} Rolled back ${repo_name}${RESET}    "
    done

    rm -rf "$feature_path"
    echo -e "${RED}${CROSS} Feature creation failed and was rolled back${RESET}"
}

# ---------------------------------------------------------------------------
# Create feature — multi-repo mode
# ---------------------------------------------------------------------------

create_worktree_multi() {
    local feature_name="$1"
    local skip_node_modules="$2"
    local keep_partial="$3"
    local only_filter="$4"
    local except_filter="$5"

    local feature_path="${WORKTREE_PARENT}/${feature_name}"

    if [[ -d "$feature_path" ]]; then
        echo -e "${RED}${CROSS} Error: Feature '${feature_name}' already exists at ${feature_path}${RESET}"
        echo -e "   ${YELLOW}To navigate to it: cd ${feature_path}${RESET}"
        exit 1
    fi

    # Validate filters
    if [[ -n "$only_filter" ]]; then
        validate_repo_filter "$only_filter" || exit 1
    fi
    if [[ -n "$except_filter" ]]; then
        validate_repo_filter "$except_filter" || exit 1
    fi

    # Build the list of target repos
    local target_repos=()
    for repo in "${SUB_REPOS[@]}"; do
        local repo_name
        repo_name=$(basename "$repo")
        if [[ -n "$only_filter" ]] && [[ ",${only_filter}," != *",${repo_name},"* ]]; then
            continue
        fi
        if [[ -n "$except_filter" ]] && [[ ",${except_filter}," == *",${repo_name},"* ]]; then
            continue
        fi
        target_repos+=("$repo")
    done

    if [[ ${#target_repos[@]} -eq 0 ]]; then
        echo -e "${RED}${CROSS} Error: No sub-repos match the specified filter${RESET}"
        exit 1
    fi

    # Warn if git identities differ
    check_git_user_consistency "${target_repos[@]}"

    echo -e "${GREEN}${BOLD}=== Creating feature '${feature_name}' (${#target_repos[@]} repos) ===${RESET}"

    mkdir -p "$feature_path"

    local successful_entries=()
    local failed=false

    for repo in "${target_repos[@]}"; do
        local repo_name
        repo_name=$(basename "$repo")
        local worktree_path="${feature_path}/${repo_name}"

        if branch_exists "$feature_name" "$repo"; then
            echo -e "  ${BLUE}${repo_name}: Branch '${feature_name}' exists, checking out...${RESET}"
            if git -C "$repo" worktree add "$worktree_path" "$feature_name" 2>/dev/null; then
                echo -e "  ${GREEN}${CHECK} ${repo_name}: worktree created${RESET}"
                successful_entries+=("${worktree_path}::${repo}")
            else
                echo -e "  ${RED}${CROSS} ${repo_name}: failed to create worktree${RESET}"
                failed=true
                break
            fi
        else
            if git -C "$repo" worktree add -b "$feature_name" "$worktree_path" 2>/dev/null; then
                echo -e "  ${GREEN}${CHECK} ${repo_name}: worktree created (new branch)${RESET}"
                successful_entries+=("${worktree_path}::${repo}")
            else
                echo -e "  ${RED}${CROSS} ${repo_name}: failed to create worktree${RESET}"
                failed=true
                break
            fi
        fi
    done

    if [[ "$failed" == true ]]; then
        if [[ "$keep_partial" != true ]]; then
            echo -e "${YELLOW}${WARNING} Rolling back successful worktrees...${RESET}"
            rollback_feature "$feature_path" "${successful_entries[@]}"
        else
            echo -e "${YELLOW}${WARNING} Partial feature created at ${feature_path} (--keep-partial)${RESET}"
        fi
        exit 1
    fi

    # Copy container-level config (no node_modules at this level)
    _copy_config_files_from "$CONTAINER_DIR" "$feature_path" true

    # Copy per-repo config and node_modules
    for repo in "${target_repos[@]}"; do
        local repo_name
        repo_name=$(basename "$repo")
        local worktree_path="${feature_path}/${repo_name}"
        _copy_config_files_from "$repo" "$worktree_path" "$skip_node_modules" "[${repo_name}]"
    done

    # Open editor
    local editor_path
    if [[ -n "$RELATIVE_PATH" ]]; then
        editor_path="${feature_path}/${RELATIVE_PATH}"
    else
        editor_path="$feature_path"
    fi

    if [[ "$USE_CURSOR" == true ]]; then
        open_in_cursor "$editor_path"
    else
        open_in_vscode "$editor_path"
    fi

    echo
    echo -e "${GREEN}${CHECK} Feature '${feature_name}' created at:${RESET}"
    echo -e "   ${CYAN}${feature_path}${RESET}"
    echo
    echo -e "${YELLOW}To navigate to your feature, run:${RESET}"
    echo -e "   ${BOLD}cd ${feature_path}${RESET}"
}

# ---------------------------------------------------------------------------
# Editor launchers (unchanged)
# ---------------------------------------------------------------------------

open_in_vscode() {
    local worktree_path=$1

    local path_to_open
    if [[ -n "$RELATIVE_PATH" ]]; then
        path_to_open="${worktree_path}/${RELATIVE_PATH}"
    else
        path_to_open="$worktree_path"
    fi

    echo -n "Opening in VS Code..."

    if command -v code &> /dev/null && code "$path_to_open" 2>/dev/null; then
        echo -e "\r${GREEN}${CHECK} Opened in VS Code at ${RELATIVE_PATH:-root}${RESET}              "
    elif [[ "$OSTYPE" == "darwin"* ]] && command -v open &> /dev/null; then
        if open -a "Visual Studio Code" "$path_to_open" 2>/dev/null; then
            echo -e "\r${GREEN}${CHECK} Opened in VS Code at ${RELATIVE_PATH:-root}${RESET}              "
        else
            echo -e "\r${YELLOW}${WARNING} Failed to open in VS Code. Please open ${path_to_open} manually.${RESET}"
        fi
    else
        echo -e "\r${YELLOW}${WARNING} VS Code not found or failed to open. Please open ${path_to_open} manually.${RESET}"
    fi
}

open_in_cursor() {
    local worktree_path=$1

    local path_to_open
    if [[ -n "$RELATIVE_PATH" ]]; then
        path_to_open="${worktree_path}/${RELATIVE_PATH}"
    else
        path_to_open="$worktree_path"
    fi

    echo -n "Opening in Cursor..."

    if command -v cursor &> /dev/null && cursor "$path_to_open" 2>/dev/null; then
        echo -e "\r${GREEN}${CHECK} Opened in Cursor at ${RELATIVE_PATH:-root}${RESET}              "
    elif [[ "$OSTYPE" == "darwin"* ]] && command -v open &> /dev/null; then
        if open -a "Cursor" "$path_to_open" 2>/dev/null; then
            echo -e "\r${GREEN}${CHECK} Opened in Cursor at ${RELATIVE_PATH:-root}${RESET}              "
        else
            echo -e "\r${YELLOW}${WARNING} Failed to open in Cursor. Please open ${path_to_open} manually.${RESET}"
        fi
    else
        echo -e "\r${YELLOW}${WARNING} Cursor not found or failed to open. Please open ${path_to_open} manually.${RESET}"
    fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

main() {
    local command=""
    local args=()
    local force_single=false
    local force_multi=false

    # Parse global flags and command
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --cursor)
                USE_CURSOR=true
                shift
                ;;
            --single)
                force_single=true
                shift
                ;;
            --multi)
                force_multi=true
                shift
                ;;
            --help|-h)
                show_help
                exit 0
                ;;
            add|list|remove|remove-all)
                command="$1"
                shift
                while [[ $# -gt 0 ]]; do
                    args+=("$1")
                    shift
                done
                break
                ;;
            *)
                if [[ -z "$command" ]]; then
                    command="$1"
                    shift
                else
                    args+=("$1")
                    shift
                fi
                ;;
        esac
    done

    if [[ -z "$command" ]]; then
        show_help
        exit 0
    fi

    # Detect mode and initialize all global state
    detect_mode "$force_single" "$force_multi"

    case "$command" in
        add)
            if [[ ${#args[@]} -eq 0 ]]; then
                echo -e "${RED}${CROSS} Error: Please specify a name for the worktree${RESET}"
                echo -e "   ${YELLOW}Usage: worktree add <name> [options]${RESET}"
                exit 1
            fi

            if [[ "$MODE" == "multi" ]]; then
                local feature_name="${args[0]}"
                local skip_node_modules=false
                local keep_partial=false
                local only_filter=""
                local except_filter=""

                for ((i = 1; i < ${#args[@]}; i++)); do
                    case "${args[$i]}" in
                        --skip-node-modules) skip_node_modules=true ;;
                        --cursor) USE_CURSOR=true ;;
                        --keep-partial) keep_partial=true ;;
                        --only)
                            i=$((i + 1))
                            only_filter="${args[$i]}"
                            ;;
                        --except)
                            i=$((i + 1))
                            except_filter="${args[$i]}"
                            ;;
                    esac
                done

                validate_feature_name "$feature_name" || exit 1
                create_worktree_multi "$feature_name" "$skip_node_modules" "$keep_partial" "$only_filter" "$except_filter"
            else
                create_worktree "${args[@]}"
            fi
            ;;

        list)
            if [[ "$MODE" == "multi" ]]; then
                list_features_multi
            else
                list_worktrees
            fi
            ;;

        remove)
            if [[ ${#args[@]} -eq 0 ]]; then
                echo -e "${RED}${CROSS} Error: Please specify which worktree to remove${RESET}"
                echo -e "   ${YELLOW}Usage: worktree remove <name> [--repo <sub-repo>]${RESET}"
                exit 1
            fi

            if [[ "$MODE" == "multi" ]]; then
                local name="${args[0]}"
                local repo_filter=""

                # Support "feature/sub-repo" shorthand
                if [[ "$name" == */* ]]; then
                    repo_filter="${name##*/}"
                    name="${name%%/*}"
                fi

                for ((i = 1; i < ${#args[@]}; i++)); do
                    case "${args[$i]}" in
                        --repo)
                            i=$((i + 1))
                            repo_filter="${args[$i]}"
                            ;;
                    esac
                done

                if [[ -n "$repo_filter" ]]; then
                    remove_sub_worktree "$name" "$repo_filter"
                else
                    remove_feature_multi "$name"
                fi
            else
                remove_worktree "${args[0]}"
            fi
            ;;

        remove-all)
            if [[ "$MODE" == "multi" ]]; then
                remove_all_worktrees_multi
            else
                remove_all_worktrees
            fi
            ;;

        *)
            echo -e "${RED}${CROSS} Error: Unknown command '${command}'${RESET}"
            echo -e "   ${YELLOW}Run 'worktree --help' to see available commands${RESET}"
            exit 1
            ;;
    esac
}

main "$@"
