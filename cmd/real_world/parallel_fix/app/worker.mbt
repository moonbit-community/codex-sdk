///|
/// Simplified worker: for each incomplete repo, check PR, create draft if needed, run AI, sync changes

///|
type RunTask = async (String, String) -> String?

///|
type CommitMessageGenerator = async (RepositoryRecord, String) -> String

///|
type PrMetadataGenerator = async (RepositoryRecord, String) -> (String, String)

///|
priv struct PrMetadata {
  state : String
  branch_name : String
  head_sha : String
  comment_count : Int32
}

///|
/// Process a single repository - simplified logic
pub async fn process_repository(
  config : WorkerConfig,
  repo : RepositoryRecord,
  run_task : RunTask,
  generate_commit_message : CommitMessageGenerator,
  generate_pr_metadata : PrMetadataGenerator,
) -> Unit {
  let repo_name = extract_repo_name(repo.url)
  @stdio.stdout.text.write("info [\{repo_name}] Processing...\n")
  let clone_path = "\{config.work_dir}/\{repo_name}"

  // Determine target repository URL if not already set
  let mut target_url = repo.target_url
  if target_url == repo.url {
    // First time processing, determine if we need a fork
    target_url = get_target_repo_url(repo.url) catch {
      e => {
        @stdio.stderr.text.write(
          "error [\{repo_name}] Failed to determine target repository: \{e}\n",
        )
        @error.reraise(e)
      }
    }

    // Update database with target URL if different from original
    if target_url != repo.url {
      update_target_url(config.db, repo.id, target_url) catch {
        e =>
          @stdio.stderr.text.write(
            "warning [\{repo_name}] Failed to update target URL in database: \{e}\n",
          )
      }
    }
  } else {
    @stdio.stdout.text.write(
      "info [\{repo_name}] Using previously determined target: \{target_url}\n",
    )
  }

  // Clone from target repository
  ensure_repo_cloned(clone_path, target_url) catch {
    e => @error.reraise(e)
  }

  // Check if PR exists and handle accordingly
  match repo.pr_number {
    Some(pr_num) => {
      // PR exists, check its status
      @stdio.stdout.text.write(
        "info [\{repo_name}] PR #\{pr_num} exists, checking status...\n",
      )

      // Get PR metadata from GitHub
      let pr_meta = get_pr_metadata(clone_path, pr_num) catch {
        e => {
          @stdio.stderr.text.write(
            "warning [\{repo_name}] Failed to get PR metadata: \{e}\n",
          )
          PrMetadata::{
            state: "UNKNOWN",
            branch_name: "",
            head_sha: "",
            comment_count: 0,
          }
        }
      }

      // Check if PR is merged or closed
      if pr_meta.state == "MERGED" || pr_meta.state == "CLOSED" {
        @stdio.stdout.text.write(
          "info [\{repo_name}] PR #\{pr_num} is \{pr_meta.state}, marking as completed\n",
        )
        mark_completed(config.db, repo.id) catch {
          e => @error.fail_with("Failed to mark repository as completed", e)
        }
        return
      }

      // PR is still open, get comments and continue work
      @stdio.stdout.text.write(
        "info [\{repo_name}] PR #\{pr_num} is \{pr_meta.state}, continuing work...\n",
      )

      // Get branch name from PR and checkout
      if !config.force && pr_cache_is_fresh(repo, pr_meta) {
        @stdio.stdout.text.write(
          "info [\{repo_name}] No new PR updates, skipping AI run\n",
        )
        return
      }
      let branch_name = pr_meta.branch_name
      checkout_branch(clone_path, branch_name) catch {
        e => @error.fail_with("Failed to checkout PR branch", e)
      }

      // Ensure .gitignore has required entries on PR branch
      ensure_gitignore_entries(clone_path, repo_name) catch {
        e =>
          @stdio.stderr.text.write(
            "warning [\{repo_name}] Failed to update .gitignore: \{e}\n",
          )
      }

      // Get PR comments and run AI task
      let comments = get_pr_comments(clone_path, pr_num)
      @stdio.stdout.text.write(
        "info [\{repo_name}] Running AI task: \{task_display_title(repo)}\n",
      )
      let prompt = task_prompt(repo, Some(comments))
      let session_id_opt = run_task(clone_path, prompt) catch {
        e => @error.fail_with("AI task failed", e)
      }
      if session_id_opt is Some(session_id) {
        @stdio.stdout.text.write(
          "info [\{repo_name}] Saving codex session ID: \{session_id}\n",
        )
        save_codex_session(config.db, repo.id, session_id) catch {
          e =>
            @stdio.stderr.text.write(
              "warning [\{repo_name}] Failed to save codex session ID: \{e}\n",
            )
        }
      } else {
        @stdio.stderr.text.write(
          "warning No thread ID available from codex session\n",
        )
      }

      // Commit AI changes, run moon tools, and push
      commit_changes(clone_path, repo, generate_commit_message) catch {
        e => @error.fail_with("Failed to commit changes", e)
      }
      run_moon_tools_and_commit(clone_path, repo_name) catch {
        e => @error.fail_with("Failed to run moon tools", e)
      }
      push_branch(clone_path, branch_name) catch {
        e => @error.fail_with("Failed to push changes", e)
      }

      // Re-fetch PR metadata to get updated head SHA after pushing
      let fresh_pr_meta = get_pr_metadata(clone_path, pr_num) catch {
        e => {
          @stdio.stderr.text.write(
            "warning [\{repo_name}] Failed to fetch fresh PR metadata: \{e}\n",
          )
          pr_meta
        }
      }
      update_pr_cache(
        config.db,
        repo.id,
        fresh_pr_meta.head_sha,
        fresh_pr_meta.comment_count,
      ) catch {
        e =>
          @stdio.stderr.text.write(
            "warning [\{repo_name}] Failed to update PR cache: \{e}\n",
          )
      }
    }
    None => {
      // No PR yet, create one if AI makes changes
      @stdio.stdout.text.write(
        "info [\{repo_name}] No PR exists, running AI to check if work is needed...\n",
      )

      // Setup branch and run AI task
      let branch_name = setup_work_branch(clone_path, config.branch_prefix) catch {
        e => @error.fail_with("Failed to setup work branch", e)
      }

      // Ensure .gitignore has required entries on the work branch
      ensure_gitignore_entries(clone_path, repo_name) catch {
        e =>
          @stdio.stderr.text.write(
            "warning [\{repo_name}] Failed to update .gitignore: \{e}\n",
          )
      }
      @stdio.stdout.text.write(
        "info [\{repo_name}] Running AI task: \{task_display_title(repo)}\n",
      )
      let prompt = task_prompt(repo, None)
      let session_id_opt = run_task(clone_path, prompt) catch {
        e => @error.fail_with("AI task failed", e)
      }
      if session_id_opt is Some(session_id) {
        @stdio.stdout.text.write(
          "info [\{repo_name}] Saving codex session ID: \{session_id}\n",
        )
        save_codex_session(config.db, repo.id, session_id) catch {
          e =>
            @stdio.stderr.text.write(
              "warning [\{repo_name}] Failed to save codex session ID: \{e}\n",
            )
        }
      } else {
        @stdio.stderr.text.write(
          "warning No thread ID available from codex session\n",
        )
      }

      // Commit AI changes and run moon tools
      commit_changes(clone_path, repo, generate_commit_message) catch {
        e => @error.fail_with("Failed to commit changes", e)
      }
      run_moon_tools_and_commit(clone_path, repo_name) catch {
        e => @error.fail_with("Failed to run moon tools", e)
      }

      // Check if there are any changes on the branch
      let has_changes = check_branch_has_changes(clone_path, branch_name) catch {
        e => @error.fail_with("Failed to check if branch has changes", e)
      }
      if not(has_changes) {
        @stdio.stdout.text.write(
          "info [\{repo_name}] No changes needed, marking as completed\n",
        )
        mark_completed(config.db, repo.id) catch {
          e => @error.fail_with("Failed to mark repository as completed", e)
        }
        return
      }

      // Push changes and create PR
      push_branch(clone_path, branch_name) catch {
        e => @error.fail_with("Failed to push branch", e)
      }
      @stdio.stdout.text.write(
        "info [\{repo_name}] Changes made, creating PR...\n",
      )
      let pr_num = create_pr_from_branch(
        clone_path, repo, branch_name, generate_pr_metadata,
      ) catch {
        e => @error.fail_with("Failed to create PR", e)
      }

      // Save PR number
      update_pr_number(config.db, repo.id, pr_num) catch {
        e => @error.fail_with("Failed to save PR number", e)
      }
      let head_sha = get_head_sha(clone_path) catch {
        e => @error.fail_with("Failed to read HEAD sha", e)
      }
      update_pr_cache(config.db, repo.id, head_sha, 0) catch {
        e =>
          @stdio.stderr.text.write("warning Failed to update PR cache: \{e}\n")
      }
      @stdio.stdout.text.write("info [\{repo_name}] PR #\{pr_num} created\n")
    }
  }
}

///|
/// Get PR branch name from GitHub
async fn get_pr_metadata(clone_path : String, pr_number : Int32) -> PrMetadata {
  let res = @process.run(
    "gh",
    [
      "pr",
      "view",
      pr_number.to_string(),
      "--json",
      "state,headRefName,headRefOid,comments",
    ],
    stdout=Collect,
    stderr=Collect,
    cwd=clone_path,
  ) catch {
    e =>
      @error.fail_with(
        "Failed to get PR metadata for \{clone_path} #\{pr_number}",
        e,
      )
  }
  if res.exit_code != 0 {
    @error.fail(
      "Failed to get PR metadata for \{clone_path} #\{pr_number}\n\{res.stderr_text()}",
    )
  }
  let parsed = @json.parse(res.stdout_text()) catch {
    e => @error.fail_with("Failed to parse PR metadata JSON", e)
  }
  match parsed {
    Object(
      {
        "state": String(state),
        "headRefName": String(branch_name),
        "headRefOid": String(head_sha),
        "comments": Array(comments),
        ..
      },
    ) =>
      PrMetadata::{
        state,
        branch_name,
        head_sha,
        comment_count: comments.length(),
      }
    _ => @error.fail("Unexpected PR metadata JSON shape")
  }
}

///|
fn pr_cache_is_fresh(repo : RepositoryRecord, pr_meta : PrMetadata) -> Bool {
  match (repo.last_pr_head_sha, repo.last_pr_comment_count) {
    (Some(head_sha), Some(comment_count)) =>
      head_sha == pr_meta.head_sha && comment_count == pr_meta.comment_count
    _ => false
  }
}

///|
async fn get_head_sha(clone_path : String) -> String {
  let stdout = execute("git", ["rev-parse", "HEAD"], cwd=clone_path) catch {
    e => @error.reraise(e)
  }
  trim_output(stdout)
}

///|
/// Update a branch to match its remote tracking branch
/// Uses git reset --hard to sync with remote, handling rebased/merged branches
async fn update_branch_from_remote(
  clone_path : String,
  branch_name : String,
) -> Unit {
  let res = @process.run(
    "git",
    ["rev-parse", "--abbrev-ref", "\{branch_name}@{u}"],
    stdout=Collect,
    stderr=Discard,
    cwd=clone_path,
  ) catch {
    e => @error.fail_with("Failed to get remote tracking branch", e)
  }
  if res.exit_code != 0 {
    // No remote tracking branch, skip update
    @stdio.stdout.text.write(
      "info Branch \{branch_name} has no remote tracking branch\n",
    )
    return
  }
  let remote_branch = trim_output(res.stdout_text())
  @stdio.stdout.text.write(
    "info Updating \{branch_name} to match remote \{remote_branch}...\n",
  )

  // Reset to remote branch (handles rebased/merged branches)
  let reset_res = @process.run(
    "git",
    ["reset", "--hard", remote_branch],
    stdout=Discard,
    stderr=Collect,
    cwd=clone_path,
  ) catch {
    e => @error.fail_with("Failed to reset to remote branch", e)
  }
  if reset_res.exit_code != 0 {
    @error.fail("Failed to reset branch to remote: \{reset_res.stderr_text()}")
  }
  @stdio.stdout.text.write(
    "info Successfully synced \{branch_name} with remote\n",
  )
}

///|
/// Checkout a branch and ensure it's updated from remote
/// If the remote branch is newer (rebased or merged), automatically sync to it
/// Also attempts to update the branch with the latest changes from the default branch
async fn checkout_branch(clone_path : String, branch_name : String) -> Unit {
  let git_repo = @git.GitRepo::discover(clone_path) catch {
    e => @error.fail_with("Failed to discover repository", e)
  }

  // First, ensure default branch is up to date
  let default_branch = git_repo.default_branch.unwrap_or("main")
  if !git_repo.checkout(default_branch) {
    @stdio.stdout.text.write(
      "warning Failed to checkout default branch \{default_branch}\n",
    )
  } else {
    // Update default branch from remote
    git_repo.pull(branch=default_branch) catch {
      _ => {
        @stdio.stdout.text.write("info Syncing default branch with remote...\n")
        update_branch_from_remote(clone_path, default_branch) catch {
          e =>
            @stdio.stderr.text.write(
              "warning Failed to sync default branch with remote: \{e}\n",
            )
        }
      }
    }
  }

  // Now checkout the PR branch
  if !git_repo.checkout(branch_name) {
    @error.fail("Failed to checkout branch \{branch_name}")
  }

  // Try to pull latest changes from remote for the PR branch
  git_repo.pull(branch=branch_name) catch {
    _ => {
      // If pull fails, try explicit reset to remote
      @stdio.stdout.text.write(
        "info Syncing \{branch_name} with remote branch...\n",
      )
      let _ = update_branch_from_remote(clone_path, branch_name) catch {
        e => {
          @stdio.stderr.text.write(
            "warning Failed to sync branch with remote: \{e}\n",
          )
          @error.reraise(e)
        }
      }
    }
  }

  // Try to update the PR branch with the latest changes from default branch
  // This helps keep the PR branch up to date with the base branch
  @stdio.stdout.text.write(
    "info Attempting to merge latest \{default_branch} into \{branch_name}...\n",
  )
  let merge_res = @process.run(
    "git",
    ["merge", "--no-edit", default_branch],
    stdout=Discard,
    stderr=Collect,
    cwd=clone_path,
  ) catch {
    e => {
      @stdio.stderr.text.write(
        "warning Failed to merge \{default_branch}: \{e}\n",
      )
      return
    }
  }
  if merge_res.exit_code != 0 {
    @stdio.stdout.text.write(
      "warning Could not merge \{default_branch} into \{branch_name}: \{merge_res.stderr_text()}\n",
    )
    @stdio.stdout.text.write("info Aborting merge...\n")
    // Abort the merge to leave the branch in a clean state
    ignore(@process.run("git", ["merge", "--abort"], cwd=clone_path)) catch {
      _ => ()
    }
  } else {
    @stdio.stdout.text.write(
      "info Successfully merged \{default_branch} into \{branch_name}\n",
    )
  }
}

///|
/// Setup a work branch for AI (without creating PR yet)
async fn setup_work_branch(
  clone_path : String,
  branch_prefix : String,
) -> String {
  let git_repo = @git.GitRepo::discover(clone_path) catch {
    e => @error.fail_with("Failed to discover repository", e)
  }

  // Get default branch
  let default_branch = git_repo.default_branch.unwrap_or("main")

  // Checkout default branch
  if !git_repo.checkout(default_branch) {
    @error.fail("Failed to checkout default branch")
  }

  // Ensure we have latest from remote (pull or reset if rebase detected)
  git_repo.pull(branch=default_branch) catch {
    _ => {
      @stdio.stdout.text.write("info Syncing default branch with remote...\n")
      update_branch_from_remote(clone_path, default_branch) catch {
        e =>
          @stdio.stderr.text.write(
            "warning Failed to sync default branch with remote: \{e}\n",
          )
      }
    }
  }

  // Create feature branch from the latest default branch
  let branch_name = "\{branch_prefix}-\{@async.now()}"
  git_repo.create_branch(branch_name, from_branch=default_branch) catch {
    e => @error.reraise(e)
  }
  @stdio.stdout.text.write(
    "info Created branch \{branch_name} from \{default_branch}\n",
  )
  branch_name
}

///|
/// Check if the feature branch has any changes compared to base branch
/// This includes both committed changes and uncommitted changes
async fn check_branch_has_changes(
  clone_path : String,
  branch_name : String,
) -> Bool {
  let git_repo = @git.GitRepo::discover(clone_path) catch {
    e => @error.fail_with("Failed to discover repository", e)
  }

  // Get default branch
  let default_branch = git_repo.default_branch.unwrap_or("main")

  // First check if there are uncommitted changes
  if git_repo.has_changes() {
    return true
  }

  // Check if there are committed changes on the branch compared to default
  let stdout = execute(
    "git",
    ["rev-list", "--count", "\{default_branch}..\{branch_name}"],
    cwd=clone_path,
  ) catch {
    e => @error.fail_with("Failed to check branch commits", e)
  }

  // Parse commit count
  let commit_count = @string.parse_int(trim_output(stdout)) catch {
    e => @error.fail_with("Failed to parse commit count", e)
  }
  commit_count > 0
}

///|
/// Commit all changes (if there are any uncommitted changes)
async fn commit_changes(
  clone_path : String,
  repo : RepositoryRecord,
  generate_commit_message : CommitMessageGenerator,
) -> Unit {
  let git_repo = @git.GitRepo::discover(clone_path) catch {
    e => @error.fail_with("Failed to discover repository", e)
  }

  // Only commit if there are uncommitted changes
  if git_repo.has_changes() {
    // Generate commit message using AI
    let diff = read_git_diff(clone_path)
    if diff.is_empty() {
      @error.fail("No changes to generate commit message for")
    }
    let commit_msg = generate_commit_message(repo, diff)
    @stdio.stdout.text.write("info Commit message: \{commit_msg}\n")
    if !git_repo.commit(commit_msg) {
      @error.fail("Failed to commit changes")
    }
  } else {
    @stdio.stdout.text.write(
      "info No uncommitted changes, AI may have already committed\n",
    )
  }
}

///|
/// Run moon fmt and moon info, then commit any changes they make
async fn run_moon_tools_and_commit(
  clone_path : String,
  repo_name : String,
) -> Unit {
  @stdio.stdout.text.write(
    "info [\{repo_name}] Running moon fmt and moon info...\n",
  )

  // Run moon fmt (allow failure)
  ignore(
    @process.run(
      "moon",
      ["fmt"],
      stdout=Discard,
      stderr=Discard,
      cwd=clone_path,
    ),
  ) catch {
    e =>
      @stdio.stderr.text.write("warning [\{repo_name}] moon fmt failed: \{e}\n")
  }

  // Run moon info (allow failure)
  ignore(
    @process.run(
      "moon",
      ["info"],
      stdout=Discard,
      stderr=Discard,
      cwd=clone_path,
    ),
  ) catch {
    e =>
      @stdio.stderr.text.write(
        "warning [\{repo_name}] moon info failed: \{e}\n",
      )
  }

  // Commit any changes from formatting and info updates
  let git_repo = @git.GitRepo::discover(clone_path) catch {
    e => @error.fail_with("Failed to discover repository", e)
  }
  if git_repo.has_changes() {
    @stdio.stdout.text.write(
      "info [\{repo_name}] Committing formatting and interface changes...\n",
    )
    if !git_repo.commit("chore: run moon fmt and moon info") {
      @stdio.stderr.text.write(
        "warning [\{repo_name}] Failed to commit moon tool changes\n",
      )
    }
  } else {
    @stdio.stdout.text.write("info [\{repo_name}] No changes from moon tools\n")
  }
}

///|
/// Push branch to remote
async fn push_branch(clone_path : String, branch_name : String) -> Unit {
  let git_repo = @git.GitRepo::discover(clone_path) catch {
    e => @error.fail_with("Failed to discover repository", e)
  }
  git_repo.push(branch=branch_name, set_upstream=true) catch {
    e => @error.reraise(e)
  }
}

///|
/// Generate PR metadata (title and body) using AI
// moved to Agent::generate_pr_metadata

///|
/// Generate commit message using AI
// moved to Agent::generate_commit_message

///|
async fn create_pr_from_branch(
  clone_path : String,
  repo : RepositoryRecord,
  branch_name : String,
  generate_pr_metadata : PrMetadataGenerator,
) -> Int32 {
  let git_repo = @git.GitRepo::discover(clone_path) catch {
    e => @error.fail_with("Failed to discover repository", e)
  }

  // Get default branch
  let default_branch = git_repo.default_branch.unwrap_or("main")

  // Generate PR metadata using AI
  @stdio.stdout.text.write("info Generating PR title and description...\n")
  let diff_summary_opt = read_diff_summary(
    clone_path, default_branch, branch_name,
  )
  let (pr_title, pr_body) = match diff_summary_opt {
    Some(diff_summary) => generate_pr_metadata(repo, diff_summary)
    None => (fallback_pr_title(), fallback_pr_body(repo.task))
  }
  @stdio.stdout.text.write("info PR title: \{pr_title}\n")

  // Extract target repo owner/name for PR creation
  let target_repo_path = repo.target_url
    .strip_suffix(".git")
    .unwrap_or(repo.target_url)
  guard target_repo_path.split("/").collect() is [.., target_owner, target_repo] else {
    @error.fail("Invalid target repository URL: \{repo.target_url}")
  }

  // Create PR using gh CLI
  // When creating a PR on a fork, we need to specify the target repo explicitly
  let res = @process.run(
    "gh",
    [
      "pr",
      "create",
      "--title",
      pr_title,
      "--body",
      pr_body,
      "--base",
      default_branch,
      "--head",
      branch_name,
      "--repo",
      "\{target_owner}/\{target_repo}",
    ],
    stdout=Collect,
    stderr=Collect,
    cwd=clone_path,
  ) catch {
    e => @error.reraise(e)
  }
  if res.exit_code != 0 {
    let error_output = res.stderr_text()
    @error.fail("gh pr create failed: \{error_output}")
  }
  let pr_url = trim_output(res.stdout_text())

  // Extract PR number from URL
  match @gh.extract_pr_number(pr_url) {
    Some(num) => num
    None => @error.fail("Failed to extract PR number from URL: \{pr_url}")
  }
}

///|
/// Ensure repository is cloned and ready
async fn ensure_repo_cloned(clone_path : String, url : String) -> Unit {
  if @fs.exists(clone_path) {
    return
  }
  @stdio.stdout.text.write("info Cloning \{url} to \{clone_path}...\n")
  let _ = @git.GitRepo::clone(url, clone_path) catch {
    e => @error.fail_with("Failed to clone repository", e)
  }
}

///|
/// Check and update .gitignore with required entries
async fn ensure_gitignore_entries(
  clone_path : String,
  repo_name : String,
) -> Unit {
  let gitignore_path = "\{clone_path}/.gitignore"

  // Check if .gitignore exists
  let content = @fs.read_text(gitignore_path) catch {
    e => {
      @stdio.stderr.text.write("warning Could not read .gitignore: \{e}\n")
      return
    }
  }

  // Check for required entries
  let mut has_build = false
  let mut has_target = false
  let mut has_target_slash = false
  for line in content.split("\n") {
    let trimmed = line.trim()
    if trimmed == "_build/" || trimmed == "_build" {
      has_build = true
    }
    if trimmed == "target" || trimmed == "/target" {
      has_target = true
    }
    if trimmed == "target/" {
      has_target_slash = true
    }
  }

  // Update .gitignore if needed
  if !has_build || !has_target || !has_target_slash {
    @stdio.stdout.text.write(
      "info [\{repo_name}] Updating .gitignore with missing entries...\n",
    )
    let mut new_content = content

    // Add _build/ if missing
    if !has_build {
      if !new_content.is_empty() && !new_content.has_suffix("\n") {
        new_content = "\{new_content}\n"
      }
      new_content = "\{new_content}_build/\n"
    }

    // Add target (for symlink) if missing
    if !has_target {
      if !new_content.is_empty() && !new_content.has_suffix("\n") {
        new_content = "\{new_content}\n"
      }
      new_content = "\{new_content}target\n"
    }

    // Add target/ (for directory) if missing
    if !has_target_slash {
      if !new_content.is_empty() && !new_content.has_suffix("\n") {
        new_content = "\{new_content}\n"
      }
      new_content = "\{new_content}target/\n"
    }

    // Write updated content
    @fs.write_text(gitignore_path, new_content) catch {
      e => @error.fail_with("Failed to update .gitignore", e)
    }

    // Stage the changes using git add
    let add_res = @process.run(
      "git",
      ["add", ".gitignore"],
      stdout=Discard,
      stderr=Collect,
      cwd=clone_path,
    ) catch {
      e => {
        @stdio.stderr.text.write("warning Failed to stage .gitignore: \{e}\n")
        return
      }
    }
    if add_res.exit_code != 0 {
      @stdio.stderr.text.write(
        "warning Failed to stage .gitignore: \{add_res.stderr_text()}\n",
      )
      return
    }

    // Commit the changes
    let commit_msg = "chore: update .gitignore for MoonBit artifacts"
    let commit_res = @process.run(
      "git",
      ["commit", "-m", commit_msg],
      stdout=Discard,
      stderr=Collect,
      cwd=clone_path,
    ) catch {
      e => {
        @stdio.stderr.text.write(
          "warning Failed to commit .gitignore update: \{e}\n",
        )
        return
      }
    }
    if commit_res.exit_code != 0 {
      @stdio.stderr.text.write(
        "warning Failed to commit .gitignore update: \{commit_res.stderr_text()}\n",
      )
    } else {
      @stdio.stdout.text.write("info Committed .gitignore update\n")
    }
  }
}

///|
/// Get PR state from GitHub
async fn get_pr_state(clone_path : String, pr_number : Int32) -> String {
  let stdout = execute(
    "gh",
    ["pr", "view", pr_number.to_string(), "--json", "state", "--jq", ".state"],
    cwd=clone_path,
  ) catch {
    e =>
      @error.fail_with(
        "Failed to get PR state for \{clone_path} #\{pr_number}",
        e,
      )
  }
  trim_output(stdout)
}

///|
/// Get PR comments for AI context
async fn get_pr_comments(clone_path : String, pr_number : Int32) -> String {
  let stdout = execute(
    "gh",
    [
      "pr",
      "view",
      pr_number.to_string(),
      "--json",
      "comments",
      "--jq",
      ".comments[] | \"\\(.author.login): \\(.body)\"",
    ],
    cwd=clone_path,
  ) catch {
    e =>
      @error.fail_with(
        "Failed to get PR comments for \{clone_path} #\{pr_number}",
        e,
      )
  }
  let comments = stdout
  if comments.is_blank() {
    "No comments yet"
  } else {
    comments
  }
}
