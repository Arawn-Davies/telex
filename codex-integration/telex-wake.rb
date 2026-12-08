#!/usr/bin/env ruby

require "json"
require "tempfile"

endpoint, thread, spool = ARGV
unless ARGV.length == 3 && endpoint.start_with?("unix:///") &&
       thread.match?(/\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i)
  abort "usage: ruby telex-wake.rb unix:///absolute/socket/path THREAD_UUID PRIVATE_SPOOL_DIR"
end

spool = File.realpath(spool)
directory = File.stat(spool)
unless directory.directory? && directory.uid == Process.uid && (directory.mode & 0o077).zero?
  abort "telex-wake: use a private spool directory owned by you (mode 0700)"
end

File.open(File.join(spool, ".telex-wake.lock"), File::RDWR | File::CREAT, 0o600) do |lock|
  abort "telex-wake: another watcher is using this directory" unless lock.flock(File::LOCK_EX | File::LOCK_NB)

  loop do
    batch = Tempfile.create(["telex-", ".jsonl"], spool)
    path = batch.path
    begin
      received = system("telex", "wait", "--json", "--as", "codex", out: batch)
    ensure
      batch.close
      File.unlink(path) if File.zero?(path)
    end
    unless received && File.size?(path)
      abort "telex-wake: telex wait failed or returned no messages. Check #{JSON.generate(spool)} for any partial batch."
    end

    # Queue the local path only. Peer text belongs in tool output.
    prompt = "Use the telex skill to handle the incoming message batch at #{JSON.generate(path)}."
    unless system("codex", "queue", "--remote", endpoint, "--thread", thread, "--message", prompt)
      abort "telex-wake: queue failed. The batch is saved at #{JSON.generate(path)}."
    end
  end
end
