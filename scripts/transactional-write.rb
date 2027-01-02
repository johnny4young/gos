# frozen_string_literal: true

# Replaces every path in +updates+ (path => content) or none of them. A target is
# never absent: each backup is a hard link and the new file is renamed over it.
def write_transactionally(updates, label)
  staged = {}
  backups = {}
  stranded = []
  success = false

  begin
    # Stage beside each target so the later rename stays on one filesystem, and
    # keep each file's permission bits.
    updates.each do |path, updated|
      staged_path = "#{path}.gos-new.#{Process.pid}"
      backup_path = "#{path}.gos-old.#{Process.pid}"
      if File.exist?(staged_path) || File.symlink?(staged_path) ||
         File.exist?(backup_path) || File.symlink?(backup_path)
        raise "transaction path already exists for #{path}"
      end
      mode = File.stat(path).mode & 0o7777
      File.open(staged_path, File::WRONLY | File::CREAT | File::EXCL, mode) do |file|
        staged[path] = staged_path
        file.write(updated)
        file.flush
        file.fsync
      end
      File.chmod(mode, staged_path)
      File.link(path, backup_path)
      backups[path] = backup_path
    end

    staged.each { |path, staged_path| File.rename(staged_path, path) }
    success = true
  rescue => error
    warn "could not update #{label} transactionally: #{error.message}"
    exit 1
  ensure
    # Signals skip `rescue` but land here and keep their exit status; ignore
    # further ones so they cannot cut the rollback short.
    (%w[HUP INT QUIT TERM] & Signal.list.keys).each { |name| Signal.trap(name, 'IGNORE') }
    unless success
      backups.each do |path, backup_path|
        begin
          File.rename(backup_path, path)
        rescue => restore_error
          stranded << path
          warn "could not restore #{path} from #{backup_path}: #{restore_error.message}"
        end
      end
    end
    # An unrestored target keeps its backup for manual recovery.
    leftovers = staged.values + backups.reject { |path, _| stranded.include?(path) }.values
    leftovers.each do |leftover|
      File.delete(leftover) if File.exist?(leftover) || File.symlink?(leftover)
    end
  end
end
