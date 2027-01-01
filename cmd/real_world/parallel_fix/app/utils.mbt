///|
/// Common utility functions for the parallel repository fixer

///|
/// Extract repository name from URL (owner/repo format)
fn extract_repo_name(url : String) -> String {
  let path = url.strip_suffix(".git").unwrap_or(url)
  guard path.split("/").collect() is [.., org, name] else { return url }
  "\{org}/\{name}"
}

///|
/// Extract owner and repo name from URL
fn extract_owner_repo(url : String) -> (String, String)? {
  let path = url.strip_suffix(".git").unwrap_or(url)
  match path.split("/").collect() {
    [.., owner, repo] => Some((owner.to_string(), repo.to_string()))
    _ => None
  }
}

///|
/// Trim whitespace from output string
fn trim_output(data : String) -> String {
  data.trim(char_set=" \t\n\r").to_string()
}

///|
/// Escape single quotes for SQL
fn escape_sql(s : String) -> String {
  s.replace(old="'", new="''")
}

///|
/// Get display title for a task (prefer summarized title).
pub fn task_display_title(repo : RepositoryRecord) -> String {
  repo.task_title.unwrap_or(repo.task)
}

///|
/// Read repository URLs from file
async fn read_repos_file(path : String) -> Array[String] {
  let content = @fs.read_text(path) catch { e => @error.reraise(e) }
  let repos = []
  for line in content.split("\n") {
    let trimmed = line.trim(char_set=" \t\n\r").to_string()
    // Skip empty lines and comments
    if !trimmed.is_empty() && !trimmed.has_prefix("#") {
      repos.push(trimmed)
    }
  }
  repos
}

///|
/// Ensure work directory exists
async fn ensure_work_dir(path : String) -> Unit {
  if (@fs.exists(path) catch { e => @error.reraise(e) }) {
    return
  }
  let parts = path.split("/").filter(fn(p) { !p.is_empty() }).collect()
  let is_absolute = path.has_prefix("/")
  let mut current = StringView::default()
  for i in 0..<parts.length() {
    let part = parts[i]
    current = if i == 0 && is_absolute {
      "/\{part}"
    } else if current.is_empty() {
      part
    } else {
      "\{current}/\{part}"
    }
    if !(@fs.exists(current) catch { e => @error.reraise(e) }) {
      @fs.mkdir(current, permission=0o755) catch {
        e => @error.fail_with("Failed to create directory \{current}", e)
      }
    }
  }
}

///|
/// Ensure database schema is initialized
async fn ensure_db_schema(db : @sqlite.Database) -> Unit {
  db.exec(schema_sql) catch {
    e => @error.fail_with("Failed to ensure database schema", e)
  }
  ensure_repo_columns(db) catch {
    e => @error.fail_with("Failed to ensure repository columns", e)
  }
}

///|
/// Ensure optional columns exist for the repositories table
async fn ensure_repo_columns(db : @sqlite.Database) -> Unit {
  let rows = db.query("PRAGMA table_info(repositories);") catch {
    e => @error.reraise(e)
  }
  let columns = @hashset.HashSet::new()
  for row in rows {
    match row {
      Object({ "name": String(name), .. }) => columns.add(name)
      _ => continue
    }
  }
  if !columns.contains("last_pr_head_sha") {
    db.exec("ALTER TABLE repositories ADD COLUMN last_pr_head_sha TEXT;") catch {
      e => @error.reraise(e)
    }
  }
  if !columns.contains("last_pr_comment_count") {
    db.exec(
      "ALTER TABLE repositories ADD COLUMN last_pr_comment_count INTEGER;",
    ) catch {
      e => @error.reraise(e)
    }
  }
  if !columns.contains("task_title") {
    db.exec("ALTER TABLE repositories ADD COLUMN task_title TEXT;") catch {
      e => @error.reraise(e)
    }
  }
}

///|
async fn execute(
  cmd : String,
  args : Array[String],
  extra_env? : Map[String, String],
  inherit_env? : Bool,
  stdin? : @process.ProcessInput,
  cwd? : String,
) -> String {
  let res = @process.run(
    cmd,
    args,
    extra_env?,
    inherit_env?,
    stdin?,
    stdout=Collect,
    stderr=Collect,
    cwd?=cwd.map(path => path[:]),
  ) catch {
    e => @error.reraise(e)
  }
  let stderr = res.stderr_text() catch { e => @error.reraise(e) }
  if res.exit_code != 0 {
    @error.fail(
      "Command \{cmd} failed with exit code \{res.exit_code}. Stderr: \{stderr}",
    )
  }
  res.stdout_text() catch {
    e => @error.reraise(e)
  }
}

///|
/// Check if permission level allows write access
fn has_write_permission(permission : String) -> Bool {
  match permission {
    "ADMIN" | "MAINTAIN" | "WRITE" => true
    _ => false
  }
}

///|
/// Check if we have write access to a repository
async fn check_write_access(repo_url : String) -> Bool {
  let (owner, repo) = match extract_owner_repo(repo_url) {
    Some(pair) => pair
    None => return false
  }
  let res = @process.run(
    "gh",
    [
      "repo",
      "view",
      "\{owner}/\{repo}",
      "--json",
      "viewerPermission",
      "--jq",
      ".viewerPermission",
    ],
    stdout=Collect,
    stderr=Discard,
  ) catch {
    _ => return false
  }
  if res.exit_code != 0 {
    return false
  }
  has_write_permission(trim_output(res.stdout_text()))
}

///|
/// Get current GitHub user login
async fn get_current_user() -> String? {
  let res = @process.run(
    "gh",
    ["api", "user", "--jq", ".login"],
    stdout=Collect,
    stderr=Discard,
  ) catch {
    _ => return None
  }
  if res.exit_code != 0 {
    return None
  }
  Some(trim_output(res.stdout_text()))
}

///|
/// Choose a fork name, adding a numeric suffix on collisions.
fn fork_candidate_name(repo : String, attempt : Int32) -> String {
  if attempt == 0 {
    repo
  } else {
    "\{repo}-\{attempt + 1}"
  }
}

///|
/// Get repository nameWithOwner and parent nameWithOwner (empty if no parent)
async fn get_repo_name_and_parent(owner_repo : String) -> (String, String)? {
  let res = @process.run(
    "gh",
    [
      "repo", "view", owner_repo, "--json", "nameWithOwner,parent", "--jq", ".nameWithOwner + \"|\" + (.parent.nameWithOwner // \"\")",
    ],
    stdout=Collect,
    stderr=Discard,
  ) catch {
    _ => return None
  }
  if res.exit_code != 0 {
    return None
  }
  let output = trim_output(res.stdout_text())
  guard output.split("|").collect() is [name, parent] else { return None }
  Some((name.to_string(), parent.to_string()))
}

///|
/// Check if a repository exists on GitHub.
async fn ensure_repo_exists(owner_repo : String) -> Unit {
  let res = @process.run(
    "gh",
    ["repo", "view", owner_repo, "--json", "nameWithOwner"],
    stdout=Discard,
    stderr=Collect,
  ) catch {
    e => @error.fail_with("Failed to check repository existence", e)
  }
  if res.exit_code != 0 {
    @error.fail("Repository not found: \{owner_repo}. \{res.stderr_text()}")
  }
}

///|
/// Create a fork with a specific name and verify the parent repository.
async fn try_create_fork_url(
  original_repo : String,
  current_user : String,
  fork_name : String,
) -> String? {
  @stdio.stdout.text.write(
    "info Creating fork \{current_user}/\{fork_name}...\n",
  )
  let res = @process.run(
    "gh",
    ["repo", "fork", original_repo, "--clone=false", "--fork-name", fork_name],
    stdout=Discard,
    stderr=Collect,
  ) catch {
    e => {
      @stdio.stderr.text.write("warning Failed to create fork: \{e}\n")
      return None
    }
  }
  if res.exit_code != 0 {
    let error_text = res.stderr_text()
    if error_text.contains("HTTP 404") {
      @error.fail("Repository not found: \{original_repo}")
    }
    @stdio.stderr.text.write("warning Failed to create fork: \{error_text}\n")
    return None
  }
  let fork_url = @async.retry(
    @async.RetryMethod::FixedDelay(2000),
    max_retry=10,
    async fn() {
      match get_repo_name_and_parent("\{current_user}/\{fork_name}") {
        Some((name, parent)) if parent == original_repo =>
          "https://github.com/\{name}.git"
        Some(_) => @error.fail("Fork parent mismatch")
        None => @error.fail("Fork not yet available in API")
      }
    },
  ) catch {
    e => {
      @stdio.stderr.text.write("warning Failed to verify fork: \{e}\n")
      return None
    }
  }
  @stdio.stdout.text.write("info Fork URL: \{fork_url}\n")
  Some(fork_url)
}

///|
/// Get the target repository URL (fork if no write access, original otherwise)
async fn get_target_repo_url(original_url : String) -> String {
  // First check if we have write access to the original repo
  if check_write_access(original_url) {
    @stdio.stdout.text.write(
      "info Write access confirmed for \{original_url}\n",
    )
    return original_url
  }
  @stdio.stdout.text.write(
    "info No write access to \{original_url}, checking for fork...\n",
  )
  let (owner, repo) = match extract_owner_repo(original_url) {
    Some((o, r)) => (o, r)
    None => @error.fail("Invalid repository URL: \{original_url}")
  }
  let current_user_opt = get_current_user() catch { _ => None }
  let current_user = match current_user_opt {
    Some(u) => u
    None => @error.fail("Unable to determine current GitHub user")
  }
  let original_repo = "\{owner}/\{repo}"
  ensure_repo_exists(original_repo) catch {
    e => @error.reraise(e)
  }
  let mut attempt = 0
  while attempt < 20 {
    let fork_name = fork_candidate_name(repo, attempt)
    let candidate_owner_repo = "\{current_user}/\{fork_name}"
    match get_repo_name_and_parent(candidate_owner_repo) {
      Some((name, parent)) =>
        if parent == original_repo {
          let fork_url = "https://github.com/\{name}.git"
          @stdio.stdout.text.write("info Using existing fork: \{fork_url}\n")
          return fork_url
        } else {
          @stdio.stdout.text.write(
            "info Fork name \{candidate_owner_repo} is not a fork of \{original_repo}, trying next...\n",
          )
        }
      None =>
        match try_create_fork_url(original_repo, current_user, fork_name) {
          Some(fork_url) => return fork_url
          None =>
            @stdio.stdout.text.write(
              "info Failed to create fork \{candidate_owner_repo}, trying next...\n",
            )
        }
    }
    attempt = attempt + 1
  }
  @error.fail("Unable to find or create a valid fork for \{original_repo}")
}
