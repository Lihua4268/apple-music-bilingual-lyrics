# frozen_string_literal: true

require 'open3'
require 'timeout'

module AmLyrics
  # 一次播放状态的快照。position / at 用于本地插值（避免每次刷新都去问 AppleScript）。
  Track = Struct.new(:state, :name, :artist, :album, :duration, :position, :at, keyword_init: true) do
    def playing?
      state == 'playing'
    end

    def paused?
      state == 'paused'
    end

    def stopped?
      state.nil? || state == 'stopped' || name.to_s.empty?
    end

    def key
      "#{artist} — #{name}"
    end

    def display
      artist.to_s.empty? ? name.to_s : "#{artist} — #{name}"
    end
  end

  class AutomationDenied < StandardError; end
  # Music.app 正忙（切歌、蓝牙重连）时读不出来，超时后重试即可，不是权限问题
  class TimeoutError < StandardError; end
  class MusicNotRunning < StandardError; end

  # 通过 AppleScript 读 Music.app 的正在播放信息。
  # 注意：首次运行 macOS 会弹「终端 想要控制 音乐」的授权框，必须点允许。
  class AppleMusic
    SCRIPT = <<~'APPLESCRIPT'
      if application "Music" is running then
      	tell application "Music"
      		set pstate to (player state as string)
      		if pstate is "stopped" then return "stopped"
      		try
      			set tname to (name of current track)
      		on error
      			return "stopped"
      		end try
      		set tartist to ""
      		set talbum to ""
      		try
      			set tartist to (artist of current track)
      		end try
      		try
      			set talbum to (album of current track)
      		end try
      		set tlen to 0
      		try
      			set tlen to (duration of current track) as integer
      		end try
      		set pos to 0
      		try
      			set pos to (player position)
      		end try
      		return pstate & "|||" & tname & "|||" & tartist & "|||" & talbum & "|||" & (tlen as string) & "|||" & (pos as string)
      	end tell
      else
      	return "stopped"
      end if
    APPLESCRIPT

    HINT = <<~TXT
      macOS 拒绝了「自动化」权限，读不到 Music.app 的播放信息。

      解决办法：
        1. 打开 系统设置 → 隐私与安全性 → 自动化
        2. 找到你运行本工具的 App（终端 / iTerm），勾上「音乐」
        3. 回到终端重新运行

      如果列表里找不到，先在终端执行一次：
        tccutil reset AppleEvents
      然后重新运行，会重新弹授权框。
    TXT

    def self.installed?
      File.exist?('/System/Applications/Music.app') || File.exist?('/Applications/Music.app')
    end

    READ_TIMEOUT = 5.0

    # 读一次播放状态。200ms 左右，别太频繁——Music.app 的主线程也要干活。
    def read
      res = self.class.run_script(SCRIPT, timeout: READ_TIMEOUT)
      # 用进程刚结束时的单调时钟做插值基准，避免把 osascript 启动耗时多算进播放进度里导致抢跑
      t_read = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise TimeoutError, "读取 Music.app 超时（#{READ_TIMEOUT.to_i}s），这一拍跳过" if res.state == :timeout

      unless res.status&.success?
        raise AutomationDenied, HINT if denied?(res.err)

        raise AutomationDenied, "osascript 调用失败：#{res.err.to_s.strip}\n#{HINT}"
      end

      parse(res.out.strip, t_read)
    end

    POS_SCRIPT = <<~'APPLESCRIPT'
      if application "Music" is running then
        tell application "Music"
          set pstate to (player state as string)
          if pstate is "stopped" then return "stopped"
          try
            return pstate & "|||" & ((player position) as string)
          on error
            return "stopped"
          end try
        end tell
      else
        return "stopped"
      end if
    APPLESCRIPT

    def running?
      read.state != 'stopped'
    rescue AutomationDenied
      false
    end

    # 轻量校准：配合原生广播通知使用时，只需读播放进度这一个标量（比完整读曲目少 4 次 Apple Event）
    def read_position
      res = self.class.run_script(POS_SCRIPT, timeout: 3.0)
      t_read = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise TimeoutError, '读取进度超时' if res.state == :timeout
      return [:stopped, 0.0, t_read] unless res.status&.success?

      raw = res.out.to_s.dup.force_encoding(Encoding::UTF_8).scrub('').strip
      return [:stopped, 0.0, t_read] if raw.empty? || raw == 'stopped'

      st, pos = raw.split('|||', 2)
      [st.to_s.strip, pos.to_s.tr(',', '.').to_f, t_read]
    end

    SEEK_SCRIPT = <<~'APPLESCRIPT'
      on run argv
        if application "Music" is not running then return "stopped"
        set targetMs to (item 1 of argv) as integer
        if targetMs < 0 then set targetMs to 0
        set targetPos to targetMs / 1000.0
        tell application "Music"
          set pstate to (player state as string)
          if pstate is "stopped" then return "stopped"
          try
            set tlen to (duration of current track)
            if tlen > 0 and targetPos > tlen - 0.05 then set targetPos to tlen - 0.05
          end try
          set player position to targetPos
          return (player state as string) & "|||" & ((player position) as string)
        end tell
      end run
    APPLESCRIPT

    # 跳转到指定秒数（传整数毫秒规避欧陆逗号小数区域设置下 AppleScript as real 转型报错）
    def seek(position)
      ms = [(position.to_f * 1000).round, 0].max
      res = self.class.run_script(SEEK_SCRIPT, ms.to_s, timeout: 3.0)
      t_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise TimeoutError, '跳转播放进度超时' if res.state == :timeout

      unless res.status&.success?
        raise AutomationDenied, HINT if denied?(res.err)

        raise AutomationDenied, "osascript 跳转失败：#{res.err.to_s.strip}"
      end

      raw = res.out.to_s.dup.force_encoding(Encoding::UTF_8).scrub('').strip
      return [:stopped, 0.0, t_at] if raw.empty? || raw == 'stopped'

      st, pos = raw.split('|||', 2)
      [st.to_s.strip, pos.to_s.tr(',', '.').to_f, t_at]
    end

    ARTWORK_SCRIPT = <<~'AS'
      on run argv
        if application "Music" is not running then return "STOPPED"
        set outPath to item 1 of argv
        set expectedName to item 2 of argv
        tell application "Music"
          if (player state as string) is "stopped" then return "STOPPED"
          try
            if expectedName is not "" and (name of current track) is not expectedName then return "SKIP"
            set d to data of artwork 1 of current track
            set f to open for access POSIX file outPath with write permission
            set eof f to 0
            write d to f
            close access f
            return "OK"
          on error
            try
              close access POSIX file outPath
            end try
            return "ERR"
          end try
        end tell
      end run
    AS

    # 取当前曲目的封面。这一步要搬几百 KB 的图，尽量避开切歌那一下。
    def self.extract_artwork(path, track_name: '', timeout: 8)
      res = run_script(ARTWORK_SCRIPT, path, track_name.to_s, timeout: timeout)
      return false unless res.state == :ok && res.out.to_s.strip.start_with?('OK')

      File.exist?(path) && File.size(path) > 512
    end

    Result = Struct.new(:state, :out, :err, :status)

    # 跑一段 AppleScript，带硬超时（IO.select 事件唤醒：无轮询延迟、也不会被管道撑满卡死）
    def self.run_script(script, *args, timeout: 6)
      out_r, out_w = IO.pipe
      err_r, err_w = IO.pipe
      cmd = ['osascript', '-e', script]
      cmd.push('--', *args.map(&:to_s)) unless args.empty?
      pid = Process.spawn(*cmd, out: out_w, err: err_w)
      out_w.close
      err_w.close

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      bufs = { out_r => +'', err_r => +'' }
      open_ios = [out_r, err_r]

      until open_ios.empty?
        rem = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        if rem <= 0
          kill_pid(pid)
          return Result.new(:timeout, '', '', nil)
        end
        ready, = IO.select(open_ios, nil, nil, [rem, 0.25].min)
        next unless ready

        ready.each do |io|
          chunk = io.read_nonblock(65_536, exception: false)
          if chunk.nil?
            open_ios.delete(io)
          elsif chunk != :wait_readable
            bufs[io] << chunk
          end
        end
      end

      _, status = Process.waitpid2(pid)
      Result.new(:ok, bufs[out_r], bufs[err_r], status)
    rescue Errno::ECHILD
      Result.new(:ok, bufs[out_r], bufs[err_r], nil)
    ensure
      [out_r, err_r].each { |io| io.close if io && !io.closed? }
    end

    def self.kill_pid(pid)
      Process.kill('TERM', pid)
      sleep 0.12
      Process.kill('KILL', pid)
    rescue StandardError
      nil
    ensure
      begin
        Process.waitpid(pid, Process::WNOHANG)
      rescue StandardError
        nil
      end
    end

    def denied?(err)
      err.include?('-10004') || err.include?('-1743') ||
        err =~ /not authori[sz]ed/i || err.include?('权限违例')
    end

    def parse(raw, t0)
      # osascript 的输出是二进制串，必须强制成 UTF-8，否则和中文拼接会报编码错误
      raw = raw.to_s.dup.force_encoding(Encoding::UTF_8).scrub('')
      return Track.new(state: 'stopped', name: '', artist: '', album: '', duration: 0, position: 0, at: t0) if raw.empty?

      parts = raw.split('|||', 6)
      state = parts[0].to_s.strip
      if state == 'stopped' || parts[1].nil?
        return Track.new(state: 'stopped', name: '', artist: '', album: '', duration: 0, position: 0, at: t0)
      end

      Track.new(
        state: state,
        name: parts[1].to_s.strip,
        artist: parts[2].to_s.strip,
        album: parts[3].to_s.strip,
        # 某些地区设置下 AppleScript 会把小数写成「62,5」
        duration: parts[4].to_s.tr(',', '.').to_f,
        position: parts[5].to_s.tr(',', '.').to_f,
        at: t0
      )
    end
  end

  # --demo 用的假播放器：不需要 Music.app、不需要授权，方便先看效果。
  class DemoPlayer
    attr_reader :track

    def initialize(start: 0.0, name: '夜に駆ける', artist: 'YOASOBI', album: 'THE BOOK', duration: 259.0)
      @start = start.to_f
      @t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @track = Track.new(state: 'playing', name: name, artist: artist, album: album,
                         duration: duration, position: start.to_f, at: @t0)
    end

    def read
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      pos = @start + (now - @t0)
      pos = pos % @track.duration if @track.duration.to_f > 0 && pos > @track.duration
      @track.position = pos
      @track.at = now
      @track
    end

    def seek(position)
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      dur = @track.duration.to_f
      pos = [position.to_f, 0.0].max
      pos = [pos, [dur - 0.05, 0.0].max].min if dur.positive?
      @start = pos
      @t0 = now
      @track.position = pos
      @track.at = now
      [@track.state, pos, now]
    end
  end
end
