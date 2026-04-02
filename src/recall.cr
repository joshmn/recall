require "db"
require "sqlite3"
require "json"
require "http/client"
require "file_utils"
require "yaml"

RECALL_DIR   = Path.home / ".local" / "share" / "recall"
DB_PATH      = (RECALL_DIR / "recall.db").to_s
LAST_PATH    = (RECALL_DIR / "last_results").to_s
CONFIG_PATH  = Path.home / ".recall"
EMBED_DIM    = 768

class Config
  include YAML::Serializable

  property lm_url : String = "http://localhost:1234"
  property embed_model : String = "text-embedding-nomic-embed-text-v1.5"
  property chat_model : String = "meta-llama-3.1-8b-instruct"
  property explain : Bool = false
  property shell : String = "/bin/zsh"
  property capture_min : Int32 = 15
  property results : Int32 = 8
  property exclude_dirs : Array(String) = [] of String
  property noise_exact : Array(String) = %w[ls pwd clear exit history]
  property noise_prefix : Array(String) = [
    "cd ", "ls ", "cat ", "less ", "more ", "man ", "which ", "echo ",
    "vim ", "vi ", "nano ", "code ", "cursor ", "open ",
    "git status", "git log", "git diff", "git branch", "git fetch",
    "git pull", "git push", "git stash list",
    "recall",
  ]
  property extra_noise_exact : Array(String) = [] of String
  property extra_noise_prefix : Array(String) = [] of String
  property starred_only : Bool = false

  def all_noise_exact
    noise_exact + extra_noise_exact
  end

  def all_noise_prefix
    noise_prefix + extra_noise_prefix
  end

  def self.load : Config
    cfg = if File.exists?(CONFIG_PATH)
      Config.from_yaml(File.read(CONFIG_PATH))
    else
      Config.from_yaml("{}")
    end
    cfg.lm_url      = ENV["RECALL_LM_URL"]     if ENV["RECALL_LM_URL"]?
    cfg.embed_model = ENV["RECALL_EMBED_MODEL"] if ENV["RECALL_EMBED_MODEL"]?
    cfg
  end
end

CFG = Config.load

def open_db : DB::Database
  FileUtils.mkdir_p(RECALL_DIR.to_s)
  db = DB.open("sqlite3://#{DB_PATH}")
  db.exec "PRAGMA journal_mode=WAL"
  db.exec <<-SQL
    CREATE TABLE IF NOT EXISTS commands (
      id          INTEGER PRIMARY KEY AUTOINCREMENT,
      command     TEXT NOT NULL,
      cwd         TEXT,
      git_repo    TEXT,
      git_branch  TEXT,
      starred     INTEGER DEFAULT 0,
      notes       TEXT,
      captured_at TEXT DEFAULT (strftime('%Y-%m-%dT%H:%M:%S', 'now'))
    )
  SQL
  db.exec <<-SQL
    CREATE TABLE IF NOT EXISTS embeddings (
      command_id INTEGER PRIMARY KEY,
      vector     BLOB NOT NULL
    )
  SQL
  db.exec <<-SQL
    CREATE TABLE IF NOT EXISTS embed_queue (
      command_id INTEGER PRIMARY KEY,
      queued_at  TEXT DEFAULT (strftime('%Y-%m-%dT%H:%M:%S', 'now'))
    )
  SQL
  db
end

def cosine_similarity(a : Array(Float32), b : Array(Float32)) : Float32
  dot = 0_f32
  mag_a = 0_f32
  mag_b = 0_f32
  a.each_with_index do |v, i|
    dot += v * b[i]
    mag_a += v * v
    mag_b += b[i] * b[i]
  end
  denom = Math.sqrt(mag_a) * Math.sqrt(mag_b)
  denom == 0 ? 0_f32 : dot / denom
end

def pack_vector(vec : Array(Float32)) : Bytes
  io = IO::Memory.new(vec.size * 4)
  vec.each { |f| io.write_bytes(f, IO::ByteFormat::LittleEndian) }
  io.to_slice
end

def unpack_vector(blob : Bytes) : Array(Float32)
  io = IO::Memory.new(blob)
  Array(Float32).new(blob.size // 4) { io.read_bytes(Float32, IO::ByteFormat::LittleEndian) }
end

def lm_chat_stream(messages : Array(NamedTuple(role: String, content: String)))
  body = {model: CFG.chat_model, messages: messages, temperature: 0.3, stream: true}.to_json
  HTTP::Client.post("#{CFG.lm_url}/v1/chat/completions",
    headers: HTTP::Headers{"Content-Type" => "application/json"}, body: body) do |res|
    res.body_io.each_line do |line|
      next unless line.starts_with?("data: ")
      data = line[6..]
      next if data.strip == "[DONE]"
      parsed = JSON.parse(data) rescue next
      delta = parsed.dig?("choices", 0, "delta", "content").try(&.as_s?)
      if delta
        print delta
        STDOUT.flush
      end
    end
  end
  puts
end

def lm_embed(text : String) : Array(Float32)
  body = {model: CFG.embed_model, input: text}.to_json
  res = HTTP::Client.post("#{CFG.lm_url}/v1/embeddings",
    headers: HTTP::Headers{"Content-Type" => "application/json"}, body: body)
  raise "embedding failed: #{res.status_code}" unless res.success?
  JSON.parse(res.body)["data"][0]["embedding"].as_a.map(&.as_f.to_f32)
end

def git_info(dir : String) : {String?, String?}
  check = Process.run("git", ["-C", dir, "rev-parse", "--git-dir"],
    output: Process::Redirect::Close, error: Process::Redirect::Close)
  return {nil, nil} unless check.success?

  repo = Process.run("git", ["-C", dir, "remote", "get-url", "origin"],
    output: Process::Redirect::Pipe, error: Process::Redirect::Close) do |p|
    p.output.gets_to_end.strip
  end
  repo = File.basename(repo, ".git")
  repo = nil if repo.empty?

  branch = Process.run("git", ["-C", dir, "branch", "--show-current"],
    output: Process::Redirect::Pipe, error: Process::Redirect::Close) do |p|
    p.output.gets_to_end.strip
  end
  branch = nil if branch.empty?

  {repo, branch}
end

def should_capture?(cmd : String, cwd : String) : Bool
  cmd = cmd.strip
  return false if cmd.size < CFG.capture_min
  return false if CFG.all_noise_exact.includes?(cmd)
  return false if CFG.all_noise_prefix.any? { |p| cmd.starts_with?(p) }
  return false if CFG.exclude_dirs.any? { |d| cwd.starts_with?(d) }
  true
end

def format_ctx(cwd : String?, repo : String?, branch : String?) : String
  if repo && branch
    "#{repo}:#{branch}"
  elsif repo
    repo
  else
    cwd || ""
  end
end

def insert_command(db : DB::Database, command : String, cwd : String, starred : Int32 = 0) : Int64
  repo, branch = git_info(cwd)
  db.exec("INSERT INTO commands (command, cwd, git_repo, git_branch, starred) VALUES (?, ?, ?, ?, ?)",
    command, cwd, repo, branch, starred)
  id = db.scalar("SELECT last_insert_rowid()").as(Int64)
  db.exec("INSERT OR IGNORE INTO embed_queue (command_id) VALUES (?)", id)
  id
end

def flush_embed_queue(db : DB::Database)
  rows = db.query_all("SELECT command_id FROM embed_queue ORDER BY queued_at LIMIT 20", as: Int64)
  return if rows.empty?

  rows.each do |cid|
    cmd = db.query_one?("SELECT command FROM commands WHERE id = ?", cid, as: String)
    next unless cmd

    begin
      vec = lm_embed(cmd)
      blob = pack_vector(vec)
      db.exec("DELETE FROM embeddings WHERE command_id = ?", cid)
      db.exec("INSERT INTO embeddings (command_id, vector) VALUES (?, ?)", cid, blob)
      db.exec("DELETE FROM embed_queue WHERE command_id = ?", cid)
    rescue ex
      STDERR.puts "embed error for #{cid}: #{ex.message}"
    end
  end
end

def semantic_search(db : DB::Database, query : String)
  q_vec = lm_embed(query)

  rows = db.query_all(
    "SELECT c.id, c.command, c.cwd, c.git_repo, c.git_branch, c.notes, e.vector \
     FROM embeddings e JOIN commands c ON c.id = e.command_id",
    as: {Int64, String, String?, String?, String?, String?, Bytes}
  )

  scored = rows.map do |id, command, cwd, repo, branch, notes, blob|
    vec   = unpack_vector(blob)
    score = cosine_similarity(q_vec, vec)
    {id: id, command: command, cwd: cwd, repo: repo, branch: branch, notes: notes, score: score}
  end

  scored.sort_by { |r| -r[:score] }.first(CFG.results)
end

def last_results : Array(String)
  File.exists?(LAST_PATH) ? File.read_lines(LAST_PATH) : [] of String
end

case ARGV[0]?

when "_capture"
  exit if CFG.starred_only
  cmd = ARGV[1..].join(" ").strip
  cwd = Dir.current
  exit unless should_capture?(cmd, cwd)
  db = open_db
  insert_command(db, cmd, cwd)
  db.close

when "star"
  db = open_db
  cmd = ARGV[1..]?.try(&.join(" ").strip)
  if cmd && !cmd.empty?
    id = insert_command(db, cmd, Dir.current, starred: 1)
    db.exec("UPDATE commands SET starred = 1 WHERE id = ?", id)
    puts "starred: #{cmd}"
  else
    row = db.query_one?("SELECT id, command FROM commands ORDER BY captured_at DESC LIMIT 1", as: {Int64, String})
    if row
      db.exec("UPDATE commands SET starred = 1 WHERE id = ?", row[0])
      puts "starred: #{row[1]}"
    else
      puts "nothing to star."
    end
  end
  db.close

when "note"
  id   = ARGV[1]?.try(&.to_i64?)
  note = ARGV[2..]?.try(&.join(" "))
  if id.nil? || note.nil? || note.empty?
    puts "usage: recall note <id> <text>"
    exit 1
  end
  db = open_db
  db.exec("UPDATE commands SET notes = ? WHERE id = ?", note, id)
  puts "noted."
  db.close

when "log"
  db = open_db
  limit = ARGV[1]?.try(&.to_i?) || 20
  rows = db.query_all(
    "SELECT id, command, cwd, git_repo, git_branch, starred, notes, captured_at \
     FROM commands ORDER BY captured_at DESC LIMIT ?",
    limit,
    as: {Int64, String, String?, String?, String?, Int32, String?, String}
  )
  if rows.empty?
    puts "nothing captured yet."
  else
    rows.each do |id, command, cwd, repo, branch, starred, notes, captured_at|
      star = starred == 1 ? "*" : " "
      ts   = captured_at[5, 11].gsub("T", " ")
      ctx  = format_ctx(cwd, repo, branch)
      puts "#{star} [#{id}] #{ts}  #{ctx}"
      puts "    #{command}"
      puts "    note: #{notes}" if notes
    end
  end
  db.close

when "add"
  cmd = ARGV[1..].join(" ").strip
  if cmd.empty?
    puts "usage: recall add <command>"
    exit 1
  end
  db = open_db
  insert_command(db, cmd, Dir.current, starred: 1)
  puts "added."
  db.close

when "run"
  n = ARGV[1]?.try(&.to_i?)
  if n.nil?
    puts "usage: recall run <n>"
    exit 1
  end
  cmd = last_results[n - 1]?
  if cmd.nil? || cmd.empty?
    puts "no result #{n} from last search"
    exit 1
  end
  Process.exec(CFG.shell, ["-c", cmd])

when "copy"
  n = ARGV[1]?.try(&.to_i?)
  if n.nil?
    puts "usage: recall copy <n>"
    exit 1
  end
  cmd = last_results[n - 1]?
  if cmd.nil? || cmd.empty?
    puts "no result #{n} from last search"
    exit 1
  end
  Process.run("pbcopy", input: IO::Memory.new(cmd), output: Process::Redirect::Close, error: Process::Redirect::Close)
  puts "copied: #{cmd}"

when "embed"
  db = open_db
  count = db.scalar("SELECT COUNT(*) FROM embed_queue").as(Int64)
  puts "#{count} in queue"
  flush_embed_queue(db)
  puts "done."
  db.close

when "config"
  puts "config: #{CONFIG_PATH}"
  puts CFG.to_yaml

when "init"
  db = open_db
  db.close
  unless File.exists?(CONFIG_PATH)
    File.write(CONFIG_PATH, Config.from_yaml("{}").to_yaml)
    puts "created #{CONFIG_PATH}"
  end
  puts "db ready at #{DB_PATH}"
  puts ""
  puts "add to ~/.zshrc:"
  puts ""
  puts "  recall_capture() { (recall _capture \"$1\" &>/dev/null &) }"
  puts "  preexec_functions+=(recall_capture)"
  puts "  r() { eval \"$(recall run $1)\"; }"
  puts ""
  puts "then: source ~/.zshrc"

when nil
  puts "usage:"
  puts "  recall <query>        semantic search"
  puts "  recall run <n>        run result n from last search"
  puts "  recall copy <n>       copy result n to clipboard"
  puts "  recall log [n]        browse recent captures"
  puts "  recall star           star the last command"
  puts "  recall note <id> ...  attach a note to a command"
  puts "  recall add <cmd>      manually save a command"
  puts "  recall embed          process embedding queue"
  puts "  recall config         show current config"
  puts "  recall init           first-time setup"

else
  explain = ARGV.includes?("--explain") || CFG.explain
  query = ARGV.reject { |a| a == "--explain" }.join(" ").strip
  db = open_db

  begin
    flush_embed_queue(db)
  rescue ex
    STDERR.puts "warning: could not flush embed queue: #{ex.message}"
  end

  results = begin
    semantic_search(db, query)
  rescue ex
    puts "could not reach LM Studio (#{CFG.lm_url}): #{ex.message}"
    db.close
    exit 1
  end

  db.close

  if results.empty?
    puts "no embedded commands yet. run some commands then: recall embed"
    exit 0
  end

  File.write(LAST_PATH, results.map { |r| r[:command] }.join("\n"))

  results.each_with_index do |r, i|
    ctx = format_ctx(r[:cwd], r[:repo], r[:branch])
    puts "  #{i + 1}. [#{ctx}] #{r[:command]}"
    puts "     note: #{r[:notes]}" if r[:notes]
  end

  if explain
    puts ""
    context_block = results.map_with_index { |r, i|
      ctx  = format_ctx(r[:cwd], r[:repo], r[:branch])
      line = "#{i + 1}. (#{ctx}) #{r[:command]}"
      line += " [note: #{r[:notes]}]" if r[:notes]
      line
    }.join("\n")
    lm_chat_stream([
      {role: "system", content: "You help a developer recall shell commands from their personal history. Be direct, concise, and technical."},
      {role: "user", content: "looking for: #{query}\n\nclosest matches from my history:\n\n#{context_block}\n\nwhich is most relevant and why? explain what it does if useful."},
    ])
  end
end
