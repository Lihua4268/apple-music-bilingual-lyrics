# frozen_string_literal: true

require 'socket'
require 'fileutils'
require 'webrick'
require 'json'
require 'digest'
require 'erb'
require 'zlib'

module AmLyrics
  # 本地网页版歌词窗（Apple Music 风格）。
  # 页面本身在 web/index.html，这里只负责：读 Music.app → 找歌词 → 边翻译边推给页面。
  class Server
    PAGE_PATH = File.join(__dir__, 'web', 'index.html')

    def self.page
      # 显式按 UTF-8 读：双击 .command 启动时 LANG 可能没设，默认编码会变成 US-ASCII
      File.read(PAGE_PATH, encoding: 'UTF-8')
    end

    def initialize(config, opts = {})
      @config = config
      @opts = opts
      @player = opts[:player] || AppleMusic.new
      @library = opts[:library] || Library.new(config, opts)
      @mutex = Mutex.new
      @track = nil
      @song = nil
      @status = :idle
      @message = nil
      @progress = nil
      @player_error = nil
      @loading_key = nil
      @refresh_key = nil
      @tried_key = nil
      @tried_ids = []
      @tried_hashes = []
      @gen = 0          # 每次（重新）加载一首歌 +1；后台线程只在自己那一代还有效时才写状态
      @rev = 0          # 歌词 / 译文每变一次 +1，页面据此判断要不要重排
      @cached_rev = -1
      @cached_lines = []
      @port = nil
      @art_path = nil
      @art_key = nil
      @page = nil
      @page_gz = nil
      @sse_mutex = Mutex.new
      @sse_clients = []
      @wake_r, @wake_w = IO.pipe
      @watcher = nil
      @next_pos_check = nil
      @float_proc = nil
    end

    def url
      "http://127.0.0.1:#{@port}"
    end

    def start(open_browser: true, float: false)
      @port = pick_port(@config.port)
      reload_page!
      server = WEBrick::HTTPServer.new(
        Port: @port,
        BindAddress: '127.0.0.1',
        AccessLog: [],
        Logger: WEBrick::Log.new(File::NULL),
        DoNotReverseLookup: true
      )

      server.mount_proc('/') do |req, res|
        if req.path == '/' || req.path == '/index.html'
          reload_page! if @page_mtime != File.mtime(PAGE_PATH)
          res['Content-Type'] = 'text/html; charset=utf-8'
          res['Cache-Control'] = 'no-store'
          res['Vary'] = 'Accept-Encoding'
          if req['Accept-Encoding'].to_s.include?('gzip')
            res['Content-Encoding'] = 'gzip'
            res.body = @page_gz
          else
            res.body = @page
          end
        else
          res.status = 404
          res['Content-Type'] = 'text/plain'
          res.body = ''
        end
      end
      server.mount_proc('/state') do |req, res|
        res['Content-Type'] = 'application/json; charset=utf-8'
        res['Cache-Control'] = 'no-store'
        res.body = JSON.generate(snapshot(req.query['rev']))
      end
      server.mount_proc('/events') { |_req, res| serve_events(res) }
      server.mount_proc('/lrc') { |_req, res| serve_lrc(res) }
      server.mount_proc('/art') { |_req, res| serve_art(res) }
      server.mount_proc('/refresh') do |_req, res|
        cur = @mutex.synchronize do
          @refresh_key = @track&.key
          @track
        end
        kick_load(cur) if cur && !cur.stopped?
        res['Content-Type'] = 'application/json'
        res.body = '{"ok":true}'
      end
      server.mount_proc('/float') do |_req, res|
        ok = !launch_float!(watch_stdin: false).nil?
        res['Content-Type'] = 'application/json'
        res.body = JSON.generate(ok: ok)
      end
      server.mount_proc('/edit') { |req, res| handle_edit(req, res) }
      server.mount_proc('/seek') { |req, res| handle_seek(req, res) }

      if @player.is_a?(AppleMusic) && !@opts[:no_native]
        @watcher = Native.start_watcher(log: ->(m) { log(m) }) { |ev| on_native_event(ev) }
        log '已启用 macOS 原生零轮询播放通知 + SSE 实时推送' if @watcher
      end

      @monitor = Thread.new { monitor_loop }
      @monitor.abort_on_exception = false
      @heartbeat = Thread.new { sse_heartbeat_loop }
      @heartbeat.abort_on_exception = false

      trap('INT') { shutdown(server) }
      trap('TERM') { shutdown(server) }

      if float
        puts "  原生置顶悬浮窗服务：#{url}"
        puts '  屏幕右上角菜单栏会出现 ♪ 图标，可随时开关鼠标穿透、切换模式或退出。'
        puts '  按 Ctrl-C 或在菜单栏点「退出悬浮歌词」停止。'
        $stdout.flush
        proc_info = launch_float!(watch_stdin: true)
        if proc_info && proc_info[:pid]
          Thread.new do
            begin
              Process.waitpid(proc_info[:pid])
            rescue StandardError
              nil
            end
            shutdown(server)
          end
        else
          warn '  ! 原生悬浮窗启动失败，回退为默认浏览器打开'
          open_browser!(url)
        end
      else
        puts "  网页歌词窗：#{url}"
        puts '  把这个页面拖到屏幕角落，调好字号后可以一直开着。'
        puts '  按 Ctrl-C 停止。'
        $stdout.flush
        open_browser!(url) if open_browser
      end
      server.start
    end

    private

    def reload_page!
      @page_mtime = File.mtime(PAGE_PATH)
      @page = self.class.page
      @page_gz = Zlib.gzip(@page)
    end

    def shutdown(server)
      puts "\n  已停止。"
      Native.stop_watcher(@watcher)
      if @float_proc && @float_proc[:stdin] && !@float_proc[:stdin].closed?
        @float_proc[:stdin].close rescue nil
      end
      @sse_mutex.synchronize do
        @sse_clients.each { |c| c[:wr].close rescue nil }
        @sse_clients.clear
      end
      begin
        server.shutdown
      rescue StandardError
        nil
      end
      exit 0
    end

    def launch_float!(watch_stdin: false)
      if @float_proc && @float_proc[:pid]
        alive = begin
          Process.kill(0, @float_proc[:pid])
          true
        rescue StandardError
          false
        end
        return @float_proc if alive
      end
      @float_proc = Native.spawn_gui(url, watch_stdin: watch_stdin, log: ->(m) { log(m) })
    end

    def serve_events(res)
      rd, wr = IO.pipe
      res['Content-Type'] = 'text/event-stream; charset=utf-8'
      res['Cache-Control'] = 'no-cache'
      res['Connection'] = 'keep-alive'
      res.chunked = true
      res.body = rd

      snap = snapshot('-1')
      wr.write_nonblock("data: #{JSON.generate(snap)}\n\n", exception: false)
      @sse_mutex.synchronize do
        @sse_clients << { wr: wr, rev: snap[:rev] }
      end
    end

    def notify_clients!
      has_clients = @sse_mutex.synchronize { !@sse_clients.empty? }
      return unless has_clients

      full = snapshot('-1')
      rev = full[:rev]
      full_msg = "data: #{JSON.generate(full)}\n\n"
      delta_msg = "data: #{JSON.generate(snapshot(rev.to_s))}\n\n"

      @sse_mutex.synchronize do
        @sse_clients.reject! do |c|
          msg = (c[:rev] == rev && full[:track]) ? delta_msg : full_msg
          begin
            c[:wr].write_nonblock(msg, exception: false)
            c[:rev] = rev
            false
          rescue IOError, Errno::EPIPE, SystemCallError
            c[:wr].close rescue nil
            true
          end
        end
      end
    end

    def sse_heartbeat_loop
      loop do
        sleep 15
        @sse_mutex.synchronize do
          @sse_clients.reject! do |c|
            begin
              c[:wr].write_nonblock(": ping\n\n", exception: false)
              false
            rescue IOError, Errno::EPIPE, SystemCallError
              c[:wr].close rescue nil
              true
            end
          end
        end
      end
    end

    def handle_edit(req, res)
      data = JSON.parse(req.body.to_s) rescue nil
      idx = data.is_a?(Hash) ? data['index'] : nil
      zh = data.is_a?(Hash) ? data['zh'].to_s : nil
      ok = false

      if !idx.nil? && !zh.nil?
        song, track = @mutex.synchronize { [@song, @track] }
        if song&.ready? && track && idx.to_i >= 0 && idx.to_i < song.lines.size
          updated = @library.update_translation(track, song.lines, idx.to_i, zh)
          if updated
            @mutex.synchronize do
              song.translations = updated
              @rev += 1
            end
            notify_clients!
            ok = true
          end
        end
      end

      res.status = ok ? 200 : 400
      res['Content-Type'] = 'application/json'
      res.body = JSON.generate(ok: ok)
    end

    def handle_seek(req, res)
      data = JSON.parse(req.body.to_s) rescue nil
      raw_pos = data.is_a?(Hash) ? data['position'] : nil
      res['Content-Type'] = 'application/json; charset=utf-8'

      unless !raw_pos.nil? && @player.respond_to?(:seek)
        res.status = 400
        res.body = '{"ok":false}'
        return
      end

      target = [raw_pos.to_f, 0.0].max
      prev_track = nil
      @mutex.synchronize do
        prev_track = @track
        if @track && !@track.stopped?
          dur = @track.duration.to_f
          target = [target, [dur - 0.05, 0.0].max].min if dur.positive?
          # 先乐观更新基准进度，防止 osascript 返回前到达的无坐标系统广播把旧进度推回前端
          @track = Track.new(
            state: @track.state, name: @track.name, artist: @track.artist,
            album: @track.album, duration: @track.duration,
            position: target, at: mono
          )
        end
      end

      begin
        st, actual_pos, t_at = @player.seek(target)
        if st == :stopped || st == 'stopped'
          @mutex.synchronize { @track = prev_track if prev_track }
          res.status = 409
          res.body = JSON.generate(ok: false, error: '当前没有正在播放的歌曲')
          return
        end

        playing_now = false
        @mutex.synchronize do
          if @track
            @track = Track.new(
              state: st, name: @track.name, artist: @track.artist,
              album: @track.album, duration: @track.duration,
              position: actual_pos, at: t_at
            )
            playing_now = @track.playing?
          else
            playing_now = (st == 'playing')
          end
          @next_pos_check = t_at + 0.6
        end
        notify_clients!
        wake_monitor!
        res.status = 200
        res.body = JSON.generate(ok: true, position: actual_pos.round(3), playing: playing_now)
      rescue AutomationDenied, TimeoutError, StandardError => e
        @mutex.synchronize do
          @track = prev_track if prev_track
          @next_pos_check = mono + 0.1
        end
        wake_monitor!
        res.status = 500
        res.body = JSON.generate(ok: false, error: e.message.lines.first.to_s.strip)
      end
    end

    def wake_monitor!
      @wake_w.write_nonblock('.', exception: false)
    rescue StandardError
      nil
    end

    # 收到 Music.app 原生系统广播（0ms 切歌 / 暂停 / 恢复，无需轮询 osascript）
    def on_native_event(ev)
      state = ev['state'].to_s
      name = ev['name'].to_s.strip
      artist = ev['artist'].to_s.strip
      album = ev['album'].to_s.strip
      dur = ev['duration'].to_f
      has_pos = !ev['position'].nil?
      ev_pos = ev['position'].to_f

      if state == 'stopped' || name.empty?
        @mutex.synchronize do
          @track = nil
          @song = nil
          @status = :idle
          @message = nil
          @progress = nil
          @loading_key = nil
          @player_error = nil
          @next_pos_check = nil
          @gen += 1
          @rev += 1
        end
        notify_clients!
        return
      end

      now = mono
      new_track = nil
      same_song = false
      @mutex.synchronize do
        if @track && @track.name == name && @track.artist == artist
          same_song = true
          interp = @track.position.to_f + (@track.playing? ? (now - @track.at) : 0.0)
          @track = Track.new(
            state: state,
            name: name,
            artist: artist,
            album: album.empty? ? @track.album : album,
            duration: dur.positive? ? dur : @track.duration,
            position: has_pos ? ev_pos : interp,
            at: now
          )
          @player_error = nil
          # 恢复播放或暂停切换后做一次轻量进度校准，防止暂停期间拖了进度条
          @next_pos_check = now + 0.2 unless has_pos
        else
          new_track = Track.new(
            state: state,
            name: name,
            artist: artist,
            album: album,
            duration: dur,
            position: has_pos ? ev_pos : 0.0,
            at: now
          )
          @track = new_track
          @probe_key = new_track.key
          @player_error = nil
          # 切歌后避开 1.3s 蓝牙音频重连窗口，再做单次轻量进度对齐
          @next_pos_check = now + 1.35
        end
      end

      kick_load(new_track) if new_track && !same_song
      notify_clients!
      wake_monitor!
    end

    def open_browser!(url)
      system('open', url)
    rescue StandardError
      nil
    end

    def pick_port(preferred)
      (0..15).each do |i|
        port = preferred + i
        begin
          probe = TCPServer.new('127.0.0.1', port)
          probe.close
          return port
        rescue Errno::EADDRINUSE
          next
        end
      end
      preferred
    end

    def mono
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def log(msg)
      @opts[:log]&.call(msg)
    end

    def monitor_loop
      return event_driven_monitor_loop if @watcher

      loop do
        changed = poll_full_track!
        sleep(changed ? [@config.poll, 1.2].max : @config.poll)
      end
    end

    # 零轮询模式：平时暂停/停止时完全不调用 osascript；仅在播放中每 5 秒做一次单标量拖动校准
    def event_driven_monitor_loop
      poll_full_track! # 启动时读一次当前状态，防止进程序前已经在播放
      loop do
        now = mono
        check_at, is_playing = @mutex.synchronize { [@next_pos_check, @track&.playing?] }
        wait =
          if check_at
            [check_at - now, 0.0].max
          elsif is_playing
            [5.0, @config.poll].max
          else
            30.0
          end

        ready, = IO.select([@wake_r], nil, nil, wait)
        @wake_r.read_nonblock(1024, exception: false) if ready

        now = mono
        due, active_track = @mutex.synchronize do
          d = (@next_pos_check && now >= @next_pos_check) || (@next_pos_check.nil? && @track&.playing?)
          @next_pos_check = nil if @next_pos_check && now >= @next_pos_check
          [d, @track]
        end
        next unless due && active_track

        begin
          st, pos, t_at = @player.read_position
          changed = false
          @mutex.synchronize do
            if @track && @track.key == active_track.key
              if st == :stopped || st == 'stopped'
                @track = nil
                @song = nil
                @status = :idle
                @loading_key = nil
                @gen += 1
                @rev += 1
                changed = true
              else
                expected = @track.position.to_f + (@track.playing? ? (t_at - @track.at) : 0.0)
                if @track.state != st || (pos - expected).abs > 0.08
                  @track = Track.new(state: st, name: @track.name, artist: @track.artist,
                                     album: @track.album, duration: @track.duration,
                                     position: pos, at: t_at)
                  changed = true
                end
              end
            end
          end
          notify_clients! if changed
        rescue TimeoutError, StandardError
          nil
        end
      end
    end

    def poll_full_track!
      changed = false
      begin
        track = @player.read
        changed = (@probe_key != track.key)
        @probe_key = track.key

        if track.stopped?
          was_active = false
          @mutex.synchronize do
            was_active = !@track.nil? || !@player_error.nil?
            @track = nil
            @song = nil
            @status = :idle
            @message = nil
            @progress = nil
            @loading_key = nil
            @player_error = nil
            @gen += 1
            @rev += 1 if was_active
          end
          notify_clients! if was_active
        else
          @mutex.synchronize do
            @track = track
            @player_error = nil
          end
          kick_load(track)
          notify_clients!
        end
      rescue TimeoutError
        nil
      rescue AutomationDenied => e
        @mutex.synchronize { @player_error = e.message.lines.first.to_s.strip }
        notify_clients!
      rescue StandardError => e
        @mutex.synchronize { @player_error = e.message }
        notify_clients!
      end
      changed
    end

    # 两步走：先把日文歌词显示出来（快），再边翻边补中文。
    # 翻译从「当前播放位置」开始往两边扩散，所以一开唱就有中文。
    def kick_load(track)
      gen = nil
      refresh = false
      @mutex.synchronize do
        return if @loading_key == track.key && @refresh_key != track.key

        refresh = !@refresh_key.nil? && @refresh_key == track.key
        @loading_key = track.key
        @refresh_key = nil
        @song = nil
        @status = :searching
        @message = nil
        @progress = nil
        @gen += 1
        @rev += 1
        gen = @gen
      end

      # 封面以前取过的话直接用缓存文件（不碰 Music.app），切歌瞬间背景就能换
      use_cached_art(track)
      notify_clients!
      if @player.is_a?(AppleMusic)
        Thread.new do
          # 切歌那一下是蓝牙重新协商音频路由的敏感时刻，别在这时候搬几百 KB 的图
          sleep 2.5
          update_art(track) if @mutex.synchronize { current?(gen) }
        end
      end

      Thread.new { load_song(track, gen, refresh) }
    end

    def current?(gen)
      @gen == gen
    end

    def load_song(track, gen, refresh)
      ex_ids, ex_hashes = @mutex.synchronize do
        if @tried_key != track.key
          @tried_key = track.key
          @tried_ids = []
          @tried_hashes = []
        end
        refresh ? [@tried_ids.dup, @tried_hashes.dup] : [[], []]
      end
      # refresh=true：「重新查找歌词」——自动排除当前已试过的版本，切换到下一条不同时间轴的候选
      song = @library.build(track, translate: false, refresh: refresh,
                                   exclude_ids: ex_ids, exclude_hashes: ex_hashes)
      if song.ready?
        rec = @library.find_record(track, refresh: false)
        if rec.is_a?(Hash)
          fp = rec['syncedLyrics'].to_s.gsub(/\s+/, '')
          @mutex.synchronize do
            if current?(gen)
              # 如果已经轮完一圈回到了之前试过的版本，清空历史以便继续循环切换
              if refresh && @tried_hashes.include?(fp)
                @tried_ids = [rec['id']].compact
                @tried_hashes = fp.empty? ? [] : [fp]
              else
                @tried_ids |= [rec['id']].compact
                @tried_hashes |= [fp] unless fp.empty?
              end
            end
          end
        end
      end
      want = song.ready? && @opts.fetch(:translate, true)
      can = want && @library.translator.available?

      fresh = @mutex.synchronize do
        next false unless current?(gen) # 已经切到别的歌了，别把旧歌词写回去

        @song = song
        @status =
          if !song.ready? then song.status
          elsif !want then :ready
          elsif !can then :no_translator
          else :translating
          end
        @message = song.message
        @progress = nil
        @rev += 1
        true
      end
      notify_clients! if fresh
      return unless fresh && can

      start_index = @mutex.synchronize { live_index(track, song) }
      @library.translations_for(
        track, song.lines,
        start_index: start_index,
        cancel: -> { @mutex.synchronize { !current?(gen) } },
        on_chunk: lambda { |indices, values|
          pushed = false
          @mutex.synchronize do
            arr = song.translations
            arr = Array.new(song.lines.size, '') unless arr.is_a?(Array) && arr.size == song.lines.size
            indices.each_with_index do |idx, j|
              v = values[j].to_s
              arr[idx] = v unless v.strip.empty?
            end
            song.translations = arr
            if current?(gen)
              @rev += 1
              pushed = true
            end
          end
          notify_clients! if pushed
        }
      ) do |done, total|
        @mutex.synchronize { @progress = "#{done}/#{total}" if current?(gen) }
        notify_clients!
      end

      @mutex.synchronize do
        if current?(gen)
          @status = :ready
          @progress = nil
        end
      end
      notify_clients!
    rescue StandardError => e
      log "加载失败：#{e.class}: #{e.message}"
      @mutex.synchronize do
        if current?(gen)
          @status = :error
          @message = e.message
        end
      end
      notify_clients!
    end

    # 当前播到第几行（用歌词行号，不是秒）
    def live_index(track, song)
      t = @track && @track.key == track.key ? @track : track
      pos = t.position.to_f
      pos += mono - t.at if t.playing?
      idx = Lrc.match_index(song.lines, pos)
      idx.negative? ? 0 : idx
    end

    def artwork_enabled?
      Config.truthy?(@config['artwork'])
    end

    def art_cache_path(track)
      key = Digest::SHA1.hexdigest([track.name, track.artist].join('|'))[0, 16]
      [key, File.join(Config.cache_dir, 'art', "#{key}.img")]
    end

    def use_cached_art(track)
      return unless artwork_enabled?

      key, path = art_cache_path(track)
      return unless File.exist?(path) && File.size(path) > 512

      @mutex.synchronize { @art_path = path; @art_key = key }
    rescue StandardError
      nil
    end

    # 把当前曲目的封面写到缓存里（Apple Music 的模糊背景就靠它）
    def update_art(track)
      return if track.nil? || track.name.to_s.empty?
      return unless artwork_enabled? && @player.is_a?(AppleMusic)

      key, path = art_cache_path(track)
      if File.exist?(path) && File.size(path) > 512
        @mutex.synchronize { @art_path = path; @art_key = key }
        return
      end

      FileUtils.mkdir_p(File.dirname(path))
      tmp = "#{path}.tmp"
      FileUtils.rm_f(tmp)
      ok = AppleMusic.extract_artwork(tmp, track_name: track.name, timeout: 8)
      ok &&= optimize_artwork(tmp)

      if ok
        FileUtils.mv(tmp, path)
        @mutex.synchronize { @art_path = path; @art_key = key }
      else
        FileUtils.rm_f(tmp)
        # 这首歌确实没有封面：退回默认渐变背景，别一直挂着上一首的封面
        @mutex.synchronize { @art_path = nil; @art_key = nil }
      end
      notify_clients!
    rescue StandardError
      nil
    end

    def image_kind(path)
      head = File.binread(path, 12).to_s.bytes
      return :png if head[0, 4] == [0x89, 0x50, 0x4E, 0x47]
      return :jpeg if head[0, 2] == [0xFF, 0xD8]
      return :webp if head[0, 4] == [0x52, 0x49, 0x46, 0x46] && head[8, 4] == [0x57, 0x45, 0x42, 0x50]

      :other
    end

    # 非网页格式（TIFF/PICT）或超过 350KB 的大图，用系统自带 sips 缩到 720px JPEG（通常 1MB+ → ~65KB）
    def optimize_artwork(path)
      need_convert = image_kind(path) == :other || File.size(path) > 350_000
      return true unless need_convert

      out = "#{path}.jpg"
      ok = system('sips', '-Z', '720', '-s', 'format', 'jpeg', '-s', 'formatOptions', '82',
                  path, '--out', out, out: File::NULL, err: File::NULL)
      if ok && File.exist?(out) && File.size(out) > 512
        FileUtils.mv(out, path)
        true
      else
        FileUtils.rm_f(out)
        image_kind(path) != :other
      end
    end

    def art_mime(path)
      case image_kind(path)
      when :png then 'image/png'
      when :webp then 'image/webp'
      else 'image/jpeg'
      end
    end

    def serve_art(res)
      path = @mutex.synchronize { @art_path }
      if path && File.exist?(path)
        res['Content-Type'] = art_mime(path)
        res['Cache-Control'] = 'public, max-age=86400'
        res.body = File.binread(path)
      else
        res.status = 404
        res['Content-Type'] = 'text/plain'
        res.body = ''
      end
    end

    # client_rev 与当前 @rev 一致时不重复序列化整首歌词，每次轮询从 ~10KB 降到 ~180B
    def snapshot(client_rev = nil)
      @mutex.synchronize do
        track = @track
        if track.nil? || track.stopped?
          return { playing: false, status: @player_error ? 'error' : 'idle', track: nil, position: 0,
                   lines: [], rev: @rev, progress: nil, message: @player_error, native: Native.supported? }
        end

        pos = track.position.to_f
        pos += mono - track.at if track.playing?
        pos = track.duration.to_f if track.duration.to_f > 0 && pos > track.duration.to_f
        pos = 0.0 if pos.negative?

        song = @song
        if song&.ready?
          if @cached_rev != @rev
            @cached_lines = song.lines.each_with_index.map do |l, i|
              { t: l.time, ja: l.text.to_s, zh: song.translation_at(i) }
            end
            @cached_rev = @rev
          end
          same_rev = !client_rev.nil? && client_rev.to_s == @rev.to_s
        else
          @cached_lines = []
          @cached_rev = -1
          same_rev = false
        end

        status = @player_error ? :error : @status
        payload = {
          playing: track.playing?,
          status: status.to_s,
          translating: status == :translating,
          message: @player_error || @message,
          progress: @progress,
          position: pos.round(3),
          rev: @rev,
          track: { name: track.name, artist: track.artist, album: track.album, duration: track.duration.to_f.round(1) },
          art: (@art_path && File.exist?(@art_path) ? "/art?v=#{@art_key}" : nil),
          source: song&.source,
          translator: song&.translator_name,
          native: Native.supported?
        }
        if same_rev
          payload[:unchanged] = true
        else
          payload[:lines] = @cached_lines
        end
        payload
      end
    end

    def serve_lrc(res)
      song = @mutex.synchronize { @song }
      unless song&.ready?
        res.status = 404
        res['Content-Type'] = 'text/plain; charset=utf-8'
        res.body = '还没有可导出的歌词'
        return
      end
      name = "#{song.track.artist} - #{song.track.name}".gsub(/[\/\\:*?"<>|]/, '_')
      res['Content-Type'] = 'text/plain; charset=utf-8'
      # 中文文件名按 RFC 5987 编码，否则 Safari / Chrome 会显示成乱码
      ascii = name.encode('ASCII', invalid: :replace, undef: :replace, replace: '_')
      res['Content-Disposition'] = "attachment; filename=\"#{ascii}.lrc\"; filename*=UTF-8''#{ERB::Util.url_encode("#{name}.lrc")}"
      res.body = song.lrc_text(style: @config['lrc_style'])
    end
  end
end
