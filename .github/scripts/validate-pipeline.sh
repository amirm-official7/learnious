#!/usr/bin/env bash
# Static checks for the Claude pipeline workflows, then the recovery tests.
#   bash .github/scripts/validate-pipeline.sh
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
cd "$ROOT"

ruby -ryaml -rtempfile -e '
errors = []
wf_dir = ".github/workflows"
files = Dir["#{wf_dir}/*.yml"].sort
claude_steps = 0
files.each do |f|
  text = File.read(f)
  begin
    y = YAML.load_file(f)
  rescue => e
    errors << "#{f}: YAML error #{e.message}"; next
  end
  name = File.basename(f)
  jobs = y["jobs"] || {}
  jobs.each do |jn, j|
    steps = j["steps"] || []
    ids = steps.map { |s| s["id"] }.compact
    steps.each_with_index do |st, i|
      label = "#{name} #{jn} step #{i + 1} (#{st["name"] || st["uses"] || "run"})"
      if st["run"]
        Tempfile.create("step") do |t|
          t.write(st["run"].gsub(/\$\{\{.*?\}\}/m, "X")); t.flush
          errors << "#{label}: bash syntax error" unless system("bash", "-n", t.path)
        end
      end
      # References to steps in this job must exist.
      st.to_s.scan(/steps\.([A-Za-z0-9_-]+)\.(?:outputs|outcome|conclusion)/).flatten.uniq.each do |sid|
        errors << "#{label}: unknown step id #{sid}" unless ids.include?(sid)
      end
      next unless st["uses"].to_s.start_with?("anthropics/claude-code-action")
      claude_steps += 1
      w = st["with"] || {}
      errors << "#{label}: must authenticate with the Claude subscription token" unless w["claude_code_oauth_token"].to_s.include?("secrets.CLAUDE_CODE_OAUTH_TOKEN")
      errors << "#{label}: must not use an API key" if w.key?("anthropic_api_key")
      errors << "#{label}: needs continue-on-error so usage limits pause instead of failing" unless st["continue-on-error"] == true
      classified = steps[(i + 1)..].any? do |s2|
        s2["env"].to_s.include?("steps.#{st["id"]}.outputs.execution_file") && s2["run"].to_s.include?("claude-usage.sh\" classify")
      end
      errors << "#{label}: no classify step reads its execution file" unless classified
      args = w["claude_args"].to_s
      errors << "#{label}: must not pin or fall back to another model" if args =~ /--model\b|--fallback-model/
      errors << "#{label}: settings must not configure a fallback model" if w["settings"].to_s.include?("fallbackModel")
      if args.include?("Bash(") && !args.include?("--disallowedTools")
        errors << "#{label}: grants shell tools without denying merge/release/force-push"
      end
    end
    # The checkpoint commits the whole worktree, so its step may only write
    # outside it (RUNNER_TEMP, GITHUB_OUTPUT).
    steps.select { |st| st["name"] == "Save progress before pausing" }.each do |st|
      st["run"].to_s.scan(/(?:\btee|>>?)\s+("?)([^\s"|;&]+)/).each do |_, target|
        next if target.start_with?("$RUNNER_TEMP", "${RUNNER_TEMP", "$GITHUB_OUTPUT", "/dev/")
        errors << "#{name} #{jn}: checkpoint step writes #{target} inside the worktree; use $RUNNER_TEMP"
      end
    end
    # Job outputs that reference steps must name real steps.
    (j["outputs"] || {}).each do |k, v|
      v.to_s.scan(/steps\.([A-Za-z0-9_-]+)\./).flatten.each do |sid|
        errors << "#{name} #{jn}: output #{k} names unknown step #{sid}" unless ids.include?(sid)
      end
    end
  end
  # needs.<job>.outputs.<x> must be declared.
  text.scan(/needs\.([a-z_-]+)\.outputs\.([a-z_]+)/).uniq.each do |jn, o|
    outs = (jobs[jn] || {})["outputs"] || {}
    errors << "#{name}: needs.#{jn}.outputs.#{o} is not declared" unless outs.key?(o)
  end
  # An unquoted " #" starts a YAML comment and silently cuts the value short.
  text.each_line.with_index do |l, n|
    next if l.strip.start_with?("#")
    # A " #" before an expression, or inside one (before its closing braces).
    if l =~ /^\s*[\w-]+:\s+[^"'"'"'|>\s].*\s#.*(\$\{\{|\}\})/
      errors << "#{name}:#{n + 1}: unquoted \" #\" truncates this value; quote it"
    end
  end
  # Policy: never pay, never merge, never deploy.
  errors << "#{name}: references ANTHROPIC_API_KEY" if text =~ /anthropic_api_key|ANTHROPIC_API_KEY/i
  text.each_line.with_index do |l, n|
    next if l.include?("disallowedTools") || l.strip.start_with?("#")
    errors << "#{name}:#{n + 1}: merges a pull request" if l =~ /gh pr merge|pulls\/[^ ]*\/merge|--auto\b/
    errors << "#{name}:#{n + 1}: enables auto-merge" if l =~ /enablePullRequestAutoMerge|auto-merge/i
  end
end
errors << "no claude-code-action steps found" if claude_steps == 0

# Every workflow the scheduler can dispatch accepts the inputs it sends.
sent = {
  "claude.yml" => %w[issue_number branch usage_retry],
  "claude-autofix.yml" => %w[pr_number mode source_number source_comment base_sha retry_round usage_retry],
  "claude-code-review.yml" => %w[pr_number usage_retry],
}
sent.each do |wf, inputs|
  y = YAML.load_file(".github/workflows/#{wf}")
  on = y["on"] || y[true]
  declared = ((on["workflow_dispatch"] || {})["inputs"] || {}).keys
  (inputs - declared).each { |i| errors << "#{wf}: scheduler sends input #{i} but it is not declared" }
  errors << "#{wf}: more than 10 dispatch inputs" if declared.size > 10
end
sched = YAML.load_file(".github/workflows/claude-usage-resume.yml")
on = sched["on"] || sched[true]
errors << "scheduler must run on a schedule" unless on["schedule"]
errors << "scheduler must not run concurrently" unless sched.dig("concurrency", "cancel-in-progress") == false

if errors.empty?
  puts "workflows: #{files.size} files, #{claude_steps} Claude steps, all checks passed"
else
  puts errors; exit 1
end
'

bash -n .github/scripts/claude-usage.sh
bash .github/scripts/test-claude-usage.sh
bash .github/scripts/test-workflow-steps.sh
bash -n .github/scripts/request-codex-review.sh
bash .github/scripts/test-codex-request.sh
bash -n .github/scripts/open-pipeline-pr.sh
bash .github/scripts/test-pr-create.sh
bash -n .github/scripts/correction-progress.sh
bash .github/scripts/test-correction-progress.sh
