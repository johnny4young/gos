# frozen_string_literal: true

# Replaces every path in +updates+ (path => content) or none of them: if a later
# rename fails, the targets already replaced are restored from their backups.
def write_transactionally(updates, label)
  staged = {}
  backups = {}
  touched = []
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
      backups[path] = backup_path
    end

    updates.each_key do |path|
      touched << path
      File.rename(path, backups.fetch(path))
      File.rename(staged.fetch(path), path)
    end
    success = true
  rescue => error
    restore_errors = []
    touched.reverse_each do |path|
      begin
        backup_path = backups.fetch(path)
        if File.exist?(backup_path) || File.symlink?(backup_path)
          File.delete(path) if File.exist?(path) || File.symlink?(path)
          File.rename(backup_path, path)
        end
      rescue => restore_error
        restore_errors << "#{path}: #{restore_error.message}"
      end
    end
    warn "could not update #{label} transactionally: #{error.message}"
    unless restore_errors.empty?
      warn "could not restore original #{label}: #{restore_errors.join('; ')}"
    end
    exit 1
  ensure
    staged.each_value do |path|
      File.delete(path) if File.exist?(path) || File.symlink?(path)
    end
    if success
      backups.each_value do |path|
        File.delete(path) if File.exist?(path) || File.symlink?(path)
      end
    end
  end
end
