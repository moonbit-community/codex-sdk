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
async fn main {
  let codex = @codex.Codex::new()
  let thread = codex.start_thread()
  let reader = @stdio.stdin
  while true {
    @stdio.stdout.write(b"\x1b]133;A\x07> \x1b]133;B\x07")
    try {
      guard reader.text.read_until("\n") is Some(line) else { break }
      if line.trim().is_empty() {
        continue
      }
      @stdio.stdout.write(b"\x1b]133;C\x07")
      @async.with_task_group(tg => {
        let turn = thread.run_streamed(line, tg)
        while turn.events.next() is Some(event) {
          match event {
            TurnStarted => @stdio.stdout.text.write("info:: Turn started\n")
            TurnCompleted(usage) =>
              @stdio.stdout.text.write(
                "info:: Turn completed. Usage: \{usage.to_json().stringify()}\n",
              )
            ItemStarted(item) =>
              if item is @codex.ThreadItem::CommandExecutionItem(command~, ..) {
                @stdio.stdout.text.write("info:: Command ")
                // store cursor position
                @stdio.stdout.text.write("\u{1b}[s")
                @stdio.stdout.text.write("started: \{command}\n")
              }
            ItemCompleted(item) =>
              if item is @codex.ThreadItem::CommandExecutionItem(status~, ..) {
                // restore cursor position
                @stdio.stdout.text.write("\u{1b}[u")
                // remove `started`, which is 7 characters
                @stdio.stdout.text.write("\u{1b}[7P")
                if status is Completed {
                  // insert spaces, which is 9 characters
                  @stdio.stdout.text.write("\u{1b}[9@")
                  @stdio.stdout.text.write("completed")
                } else {
                  // insert spaces, which is 6 characters
                  @stdio.stdout.text.write("\u{1b}[6@")
                  @stdio.stdout.text.write("failed")
                }
                // move cursor to the next line
                @stdio.stdout.text.write("\u{1b}[E")
              } else if item is @codex.AgentMessageItem(text~, ..) {
                @stdio.stdout.text.write("info:: Agent message completed\n")
                @stdio.stdout.text.write(text)
                @stdio.stdout.text.write("\n")
              }
            TurnFailed(e) => {
              @stdio.stderr.text.write("error:: \{e.message}")
              fail(e.message)
            }
            ThreadErrorEvent(e) => {
              @stdio.stderr.text.write("error:: \{e}")
              fail(e)
            }
            ThreadStarted(..) => ()
            ItemUpdated(_) => ()
          }
        }
      })
      @stdio.stdout.write(b"\x1b]133;D;0\x07")
    } catch {
      @io.ReaderError::UnexpectedEof => {
        let line = reader.text.read_all()
        if !line.trim().is_empty() {
          let turn = thread.run(line)
          @stdio.stdout.text.write(turn.final_response)
          @stdio.stdout.text.write("\n")
        }
        break
      }
      e => raise e
    }
  }
}
