// Copyright 2026 International Digital Economy Academy
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

///|
/// GitHub CLI (gh) wrapper for MoonBit
/// Provides high-level operations for working with GitHub pull requests

///|
/// Check if GitHub CLI (gh) is available
pub async fn is_available() -> Bool {
  let res = @process.run("which", ["gh"], stdout=Discard, stderr=Discard) catch {
    _ => return false
  }
  res.exit_code == 0
}

///|
/// Ensure GitHub CLI is available, raise error if not
pub async fn ensure_available() -> Unit raise Error {
  if !is_available() {
    raise Failure::Failure(
      "GitHub CLI (gh) is not available. Please install gh.",
    )
  }
}

///|
/// PR state information from GitHub
pub struct PrInfo {
  number : Int32
  url : String
  state : String // OPEN, CLOSED, MERGED
  mergeable : String // MERGEABLE, CONFLICTING, UNKNOWN
  review_decision : String // APPROVED, CHANGES_REQUESTED, REVIEW_REQUIRED, or empty
}

///|
/// Create a pull request
/// Returns the PR URL on success
pub async fn create_pr(
  repo_path : String,
  title : String,
  body : String,
  base : String,
  head : String,
) -> String raise Error {
  ensure_available()
  let res = @process.run(
    "gh",
    [
      "pr", "create", "--title", title, "--body", body, "--base", base, "--head",
      head,
    ],
    stdout=Collect,
    stderr=Collect,
    cwd=repo_path,
  ) catch {
    e => raise Failure::Failure("Failed to run gh pr create: \{e}")
  }
  if res.exit_code != 0 {
    let error_output = res.stderr_text()
    raise Failure::Failure("gh pr create failed: \{error_output}")
  }
  res.stdout_text().trim(char_set=" \t\n\r").to_owned()
}

///|
/// Extract PR number from GitHub PR URL
/// Example: https://github.com/owner/repo/pull/123 -> Some(123)
pub fn extract_pr_number(pr_url : StringView) -> Int32? {
  let parts = pr_url.split("/").to_array()
  if parts.length() > 0 {
    let last = parts[parts.length() - 1].to_owned().trim(char_set=" \t\n\r")
    let num = @string.parse_int(last) catch { _ => -1 }
    if num > 0 {
      Some(num)
    } else {
      None
    }
  } else {
    None
  }
}

///|
/// Get PR state information from GitHub
pub async fn get_pr_state(repo_path : String, pr_number : Int32) -> PrInfo {
  let res = @process.run(
    "gh",
    [
      "pr",
      "view",
      pr_number.to_string(),
      "--json",
      "number,url,state,mergeable,reviewDecision",
    ],
    stdout=Collect,
    stderr=Collect,
    cwd=repo_path,
  ) catch {
    e => @error.reraise(e)
  }
  if res.exit_code != 0 {
    @error.fail(
      (
        $|Error: \{res.stdout_text()}\{res.stderr_text()}
        $|PR Number: \{pr_number}
        $|
      ),
    )
  }
  let output = res.stdout_text().trim(char_set=" \t\n\r").to_owned()
  let json = @json.parse(output) catch {
    e => @error.fail_with("Failed to parse JSON", e)
  }
  match json {
    Object(
      {
        "number": Number(number, ..),
        "url": String(url),
        "state": String(state),
        "mergeable": String(mergeable),
        "reviewDecision": String(review_decision),
        ..
      },
    ) => { number: number.to_int(), url, state, mergeable, review_decision, }
    _ => @error.fail("Unexpected JSON format: \{json.stringify()}")
  }
}

///|
/// Get PR review comments
pub async fn get_pr_comments(
  repo_path : String,
  pr_number : Int32,
) -> String raise Error {
  ensure_available()
  let res = @process.run(
    "gh",
    ["pr", "view", pr_number.to_string(), "--comments"],
    stdout=Collect,
    stderr=Collect,
    cwd=repo_path,
  ) catch {
    e => raise Failure::Failure("Failed to fetch PR comments: \{e}")
  }
  if res.exit_code != 0 {
    raise Failure::Failure(
      "Failed to fetch PR comments: \{res.stdout_text()}\{res.stderr_text()}",
    )
  }
  res.stdout_text()
}

///|
/// List PRs for a specific branch
/// Returns array of PR info
pub async fn list_prs_for_branch(
  repo_path : String,
  branch : String,
) -> Array[PrInfo] {
  ensure_available() catch {
    _ => return []
  }
  let res = @process.run(
    "gh",
    [
      "pr", "list", "--head", branch, "--json", "number,url,state,mergeable,reviewDecision",
    ],
    stdout=Collect,
    cwd=repo_path,
  ) catch {
    _ => return []
  }
  if res.exit_code != 0 {
    return []
  }
  let output = res.stdout_text().trim(char_set=" \t\n\r").to_owned()
  let json = @json.parse(output) catch { _ => return [] }
  let result = []
  match json {
    Array(prs) =>
      for pr in prs {
        match pr {
          Object(obj) => {
            let number = match obj.get("number") {
              Some(Number(n, ..)) => n.to_int()
              _ => continue
            }
            let url = match obj.get("url") {
              Some(String(s)) => s
              _ => continue
            }
            let state = match obj.get("state") {
              Some(String(s)) => s
              _ => "UNKNOWN"
            }
            let mergeable = match obj.get("mergeable") {
              Some(String(s)) => s
              _ => "UNKNOWN"
            }
            let review_decision = match obj.get("reviewDecision") {
              Some(String(s)) => s
              _ => ""
            }
            result.push(PrInfo::{
              number,
              url,
              state,
              mergeable,
              review_decision,
            })
          }
          _ => continue
        }
      }
    _ => ()
  }
  result
}
