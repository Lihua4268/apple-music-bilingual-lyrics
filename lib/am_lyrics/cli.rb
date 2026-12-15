# frozen_string_literal: true

require 'optparse'
require 'json'
require 'fileutils'

module AmLyrics
  # 跟着播放进度刷新终端画面的主循环
  class SyncRunner
    def initialize(player:, library:, view:, config:, opts: {})
      @player = player
      @library = library
      @view = view
      @config = config
      @opts = opts
      @mutex = Mutex.new
      @song = nil
      @status = :idle
      @message = nil
      @progress = nil
      @key = nil
      @latest = nil
      @read_error = nil
      @poller = nil
    end

    def run
      @view.start
      install_traps
      start_poller

      loop do
        track, error = @mutex.synchronize { [@latest, @read_error] }

        if error.is_a?(AutomationDenied)
          @view.stop
          warn "\n#{error.message}"
          return 1
        end

        if track.nil? || track.stopped?
          @view.draw(song: nil, status: :idle,
                     message: '在 Music.app 里播放一首日语歌，这里会自动跟上')
        else
          start_load(track) if track.key != @key
          song, status, message, progress = @mutex.synchronize { [@song, @status, @message, @progress] }
          @view.draw(song: song, position: current_position(track),
                     status: status, message: message, extra: progress)
        end
        sleep @opts[:rate] || 0.2
      end
      0
    rescue Interrupt
      0
    ensure
      Native.stop_watcher(@watcher)
      @view.stop
    end

    private

    # 优先使用 macOS 原生系统广播（零轮询、切歌毫秒级响应），不可用时自动退回慢速轮询
    def start_poller
      if @player.is_a?(AppleMusic) && !@opts[:no_native]
        @wake_r, @wake_w = IO.pipe
        @watcher = Native.start_watcher { |ev| on_native_event(ev) }
      end
      return start_event_poller if @watcher

      interval = [@config.poll.to_f, 0.5].max
      @poller = Thread.new do
        loop do
          changed = false
          begin
            fresh = @player.read
            changed = (@probe_key != fresh.key)
            @probe_key = fresh.key
            @read_count = (@read_count || 0) + 1
            warn "  · 读取 Music.app 第 #{@read_count} 次" if @opts[:verbose]
            @mutex.synchronize do
              @latest = fresh
              @read_error = nil
            end
          rescue TimeoutError
            @mutex.synchronize { @read_error = nil }
          rescue AutomationDenied => e
            @mutex.synchronize { @read_error = e }
            break
          rescue StandardError
            @mutex.synchronize { @read_error = nil }
          end
          sleep(changed ? [interval, 1.5].max : interval)
        end
      end
      @poller.abort_on_exception = false
    end

    def on_native_event(ev)
      state = ev['state'].to_s
      name = ev['name'].to_s.strip
      artist = ev['artist'].to_s.strip
      album = ev['album'].to_s.strip
      dur = ev['duration'].to_f
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      @mutex.synchronize do
        if state == 'stopped' || name.empty?
          @latest = Track.new(state: 'stopped', name: '', artist: '', album: '', duration: 0, position: 0, at: now)
          @next_pos_check = nil
        elsif @latest && @latest.name == name && @latest.artist == artist
          interp = @latest.position.to_f + (@latest.playing? ? (now - @latest.at) : 0.0)
          pos = ev['position'].nil? ? interp : ev['position'].to_f
          @latest = Track.new(state: state, name: name, artist: artist,
                              album: album.empty? ? @latest.album : album,
                              duration: dur.positive? ? dur : @latest.duration,
                              position: pos, at: now)
          @next_pos_check = now + 0.2 if ev['position'].nil?
        else
          pos = ev['position'].nil? ? 0.0 : ev['position'].to_f
          @latest = Track.new(state: state, name: name, artist: artist, album: album,
                              duration: dur, position: pos, at: now)
          @next_pos_check = now + 1.4
        end
        @read_error = nil
      end
      @wake_w.write_nonblock('.', exception: false) rescue nil
    end

    def start_event_poller
      @poller = Thread.new do
        begin
          fresh = @player.read
          @mutex.synchronize { @latest = fresh; @read_error = nil }
        rescue AutomationDenied => e
          @mutex.synchronize { @read_error = e }
        rescue StandardError
          nil
        end

        loop do
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          check_at, is_playing = @mutex.synchronize { [@next_pos_check, @latest&.playing?] }
          wait = check_at ? [check_at - now, 0.0].max : (is_playing ? [5.0, @config.poll.to_f].max : 30.0)
          ready, = IO.select([@wake_r], nil, nil, wait)
          @wake_r.read_nonblock(1024, exception: false) if ready

          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          due, cur = @mutex.synchronize do
            d = (@next_pos_check && now >= @next_pos_check) || (@next_pos_check.nil? && @latest&.playing?)
            @next_pos_check = nil if @next_pos_check && now >= @next_pos_check
            [d, @latest]
          end
          next unless due && cur && !cur.stopped?

          begin
            st, pos, t_at = @player.read_position
            @mutex.synchronize do
              if @latest && @latest.key == cur.key
                if st == :stopped || st == 'stopped'
                  @latest = Track.new(state: 'stopped', name: '', artist: '', album: '', duration: 0, position: 0, at: t_at)
                else
                  @latest = Track.new(state: st, name: @latest.name, artist: @latest.artist,
                                      album: @latest.album, duration: @latest.duration, position: pos, at: t_at)
                end
              end
            end
          rescue StandardError
            nil
          end
        end
      end
      @poller.abort_on_exception = false
    end

    def install_traps
      %w[INT TERM].each do |sig|
        trap(sig) do
          Native.stop_watcher(@watcher)
          @view.stop
          exit 0
        end
      end
    end

    def translate?
      @opts.fetch(:translate, true) && @library.translator.available?
    end

    def set_state(status, message = nil, progress = nil)
      @mutex.synchronize do
        @status = status
        @message = message
        @progress = progress
      end
    end

    def publish(song, status, message = nil)
      @mutex.synchronize do
        @song = song
        @status = status
        @message = message
        @progress = nil
      end
    end

    def start_load(track)
      @key = track.key
      @mutex.synchronize do
        @song = nil
        @status = :searching
        @message = nil
        @progress = nil
      end

      Thread.new do
        begin
          # 先只拿歌词：日文立刻可看，中文随后一批批补上来
          song = @library.build(track, translate: false)
          publish(song, song.ready? ? :ready : song.status, song.message)

          next unless song.ready? && translate?

          start_index = index_now(song, track)
          set_state(:ready, nil, "0/#{song.lines.count { |l| !l.text.to_s.strip.empty? }}")

          @library.translations_for(
            track, song.lines,
            start_index: start_index,
            cancel: -> { @key != track.key }, # 切歌就停，省下没用的 API 调用
            on_chunk: lambda { |indices, values|
              @mutex.synchronize do
                arr = song.translations
                arr = Array.new(song.lines.size, '') unless arr.is_a?(Array) && arr.size == song.lines.size
                indices.each_with_index do |idx, j|
                  v = values[j].to_s
                  arr[idx] = v unless v.strip.empty?
                end
                song.translations = arr
                @song = song
              end
            }
          ) { |done, total| set_state(:ready, nil, "#{done}/#{total}") }

          publish(song, :ready)
        rescue TranslationError => e
          publish(@mutex.synchronize { @song }, :error, e.message)
        rescue StandardError => e
          publish(nil, :error, e.message)
        end
      end
    end

    # 当前播到第几行，用来决定先翻哪一段
    def index_now(song, track)
      idx = AmLyrics::Lrc.match_index(song.lines, current_position(track))
      idx.negative? ? 0 : idx
    end

    def current_position(track)

      pos = track.position.to_f
      pos += Process.clock_gettime(Process::CLOCK_MONOTONIC) - track.at if track.playing?
      pos = track.duration.to_f if track.duration.to_f > 0 && pos > track.duration.to_f
      pos.negative? ? 0.0 : pos
    end
  end

  class CLI
    HELP = <<~TXT
      am-lyrics #{VERSION} — 给 Apple Music 的日语歌加中文翻译

      用法：
        am-lyrics <命令> [选项]

      命令：
        sync            在终端里实时显示「日文 + 中文」同步歌词（最常用）
        float           打开 macOS 原生无边框置顶毛玻璃歌词窗 + 菜单栏 ♪ 图标（不依赖 Chrome/Edge）
        serve           打开本地网页歌词窗（支持 Safari / Edge / Chrome）
        lrc             导出双语 .lrc 文件（给 LyricsX 之类的歌词软件用）
        cache           查看缓存占用，或用 `cache slim` 一键压缩存量封面缓存
        now             看当前播放的歌曲信息
        find            手动按歌名/歌手找歌词并翻译
        doctor          检查环境、权限、网络、翻译配置
        config          查看/修改配置
        version         版本号
        help            这段帮助

      例子：
        am-lyrics sync                          # 终端同步歌词
        am-lyrics float                         # 原生桌面置顶悬浮条（支持鼠标穿透）
        am-lyrics serve --port 8777             # 网页版
        am-lyrics cache slim                    # 批量压缩历史专辑封面缓存
        am-lyrics lrc --out ~/Music/Lyrics      # 导出双语 LRC
        am-lyrics find --track 夜に駆ける --artist YOASOBI
        am-lyrics config set api_key sk-xxxx    # 保存翻译 API Key

      常用选项：
        --translator NAME   deepseek / openai / mymemory / none
        --model NAME        模型名（默认 deepseek-chat）
        --key KEY           API Key（也可用 DEEPSEEK_API_KEY 环境变量）
        --lang zh-CN        目标语言
        --demo              用假播放器演示，不需要 Music.app 和授权
        --no-translate      只显示日文，不翻译
        --no-artwork        不提取专辑封面（对 Music.app 更省）
        --poll 2            读取播放状态的间隔秒数，默认 1.0
        -v, --verbose       打印调试信息
    TXT

    def initialize(argv)
      @argv = argv.dup
      @argv = ['help'] if @argv.empty?
    end

    def run
      cmd = @argv.shift
      case cmd
      when 'sync' then cmd_sync
      when 'serve' then cmd_serve
      when 'float', 'hud' then cmd_float
      when 'lrc', 'export' then cmd_lrc
      when 'cache' then cmd_cache
      when 'now' then cmd_now
      when 'find', 'search' then cmd_find
      when 'doctor', 'check' then cmd_doctor
      when 'config' then cmd_config
      when 'version', '--version', '-v' then puts "am-lyrics #{VERSION}"
      when 'help', '--help', '-h' then puts HELP
      else
        warn "未知命令：#{cmd}\n\n#{HELP}"
        1
      end
    end

    # ---------------- sync ---------------- #

    def cmd_sync
      opts = {}
      parser = OptionParser.new do |o|
        o.banner = '用法：am-lyrics sync [选项]'
        add_common(o, opts)
        o.on('--demo', '用假播放器演示') { opts[:demo] = true }
        o.on('--start SECONDS', Float, '演示模式从第几秒开始') { |v| opts[:start] = v }
        o.on('--once', '只渲染一帧就退出（方便脚本调用）') { opts[:once] = true }
        o.on('--rate SECONDS', Float, '刷新间隔，默认 0.2') { |v| opts[:rate] = v }
        o.on('--no-color', '不输出颜色') { opts[:color] = false }
      end
      parser.parse!(@argv)

      config = config_with(opts)
      demo_defaults(config, opts)
      player = opts[:demo] ? DemoPlayer.new(start: opts[:start] || 0.0) : AppleMusic.new
      library = library_with(config, opts)
      view = TerminalView.new(color: opts[:color], context: config['context_before'].to_i)

      if opts[:once]
        track = player.read
        song = library.build(track, translate: opts.fetch(:translate, true))
        view.plain_frame(song: song, position: track.position.to_f, status: song.status,
                         message: song.message).each { |l| puts l }
        return 0
      end

      say_welcome(config, opts) if opts[:verbose]
      SyncRunner.new(player: player, library: library, view: view, config: config, opts: opts).run
    end

    # ---------------- serve / float ---------------- #

    def cmd_serve(force_float: false)
      opts = { float: force_float }
      parser = OptionParser.new do |o|
        o.banner = "用法：am-lyrics #{force_float ? 'float' : 'serve'} [选项]"
        add_common(o, opts)
        o.on('--demo', '用假播放器演示') { opts[:demo] = true }
        o.on('--start SECONDS', Float, '演示模式从第几秒开始') { |v| opts[:start] = v }
        o.on('--port PORT', Integer, '端口，默认 8777') { |v| opts[:port] = v }
        o.on('--float', '以 macOS 原生置顶悬浮窗启动（不打开浏览器）') { opts[:float] = true }
        o.on('--no-open', '不自动打开浏览器') { opts[:no_open] = true }
        o.on('--dev', '每次刷新页面都重新读取 web/index.html（改界面时用）') { opts[:dev] = true }
      end
      parser.parse!(@argv)

      config = config_with(opts)
      config['port'] = opts[:port] if opts[:port]
      demo_defaults(config, opts)
      player = opts[:demo] ? DemoPlayer.new(start: opts[:start] || 0.0) : AppleMusic.new
      library = library_with(config, opts)

      puts "\n  am-lyrics — Apple Music 中日双语歌词"
      Server.new(config, player: player, library: library, log: logger(opts),
                         translate: opts.fetch(:translate, true), dev: opts[:dev],
                         no_native: opts[:no_native]).start(
                           open_browser: !opts[:no_open] && !opts[:float],
                           float: opts[:float]
                         )
      0
    end

    def cmd_float
      cmd_serve(force_float: true)
    end

    # ---------------- lrc ---------------- #

    def cmd_lrc
      opts = {}
      parser = OptionParser.new do |o|
        o.banner = '用法：am-lyrics lrc [选项]'
        add_common(o, opts)
        o.on('--track NAME', '歌名') { |v| opts[:track] = v }
        o.on('--artist NAME', '歌手') { |v| opts[:artist] = v }
        o.on('--album NAME', '专辑') { |v| opts[:album] = v }
        o.on('--duration SECONDS', Float, '时长（秒），用于精确匹配') { |v| opts[:duration] = v }
        o.on('--out DIR', '输出目录，默认 ~/Music/Lyrics') { |v| opts[:out] = v }
        o.on('--style STYLE', 'inline 或 stack') { |v| opts[:style] = v }
        o.on('--refresh', '忽略缓存重新抓取') { opts[:refresh] = true }
      end
      parser.parse!(@argv)

      config = config_with(opts)
      library = library_with(config, opts)
      track = resolve_track(opts)
      return 1 if track.nil?

      puts "  歌曲：#{track.display}"
      fallback_notice
      song = library.build(track, translate: opts.fetch(:translate, true), refresh: opts[:refresh],
                                  on_status: progress_printer)
      unless song.ready?
        warn "  ✕ #{song.message}"
        return 1
      end

      out_dir = File.expand_path(opts[:out] || config['lrc_dir'])
      FileUtils.mkdir_p(out_dir)
      filename = "#{track.artist} - #{track.name}".gsub(/[\/\\:*?"<>|]/, '_').strip
      filename = 'lyrics' if filename.empty?
      path = File.join(out_dir, "#{filename}.lrc")
      File.write(path, song.lrc_text(style: opts[:style] || config['lrc_style']))
      puts "  ✓ 已写入 #{path}"
      puts "    共 #{song.lines.size} 行，#{song.bilingual? ? '中日对照' : '仅日文'}"
      unless song.bilingual?
        puts
        puts '    ! 目前没有可用的翻译服务，只导出了日文歌词。'
        puts '      想中日对照的话：am-lyrics config set api_key sk-xxxx'
        puts '      或者加上 --translator mymemory 用免费后端。'
      end
      0
    end

    # ---------------- now ---------------- #

    def cmd_now
      opts = {}
      parser = OptionParser.new do |o|
        o.banner = '用法：am-lyrics now'
        add_common(o, opts)
      end
      parser.parse!(@argv)

      track = AppleMusic.new.read
      if track.stopped?
        puts '  Music.app 当前没有在播放。'
        return 0
      end
      puts "  歌曲：#{track.name}"
      puts "  歌手：#{track.artist}"
      puts "  专辑：#{track.album}" unless track.album.to_s.empty?
      puts "  进度：#{fmt_time(track.position)} / #{fmt_time(track.duration)}（#{track.state}）"
      0
    rescue AutomationDenied, TimeoutError => e
      warn e.message
      1
    end

    # ---------------- find ---------------- #

    def cmd_find
      opts = {}
      parser = OptionParser.new do |o|
        o.banner = '用法：am-lyrics find --track 歌名 --artist 歌手'
        add_common(o, opts)
        o.on('--track NAME', '歌名') { |v| opts[:track] = v }
        o.on('--artist NAME', '歌手') { |v| opts[:artist] = v }
        o.on('--album NAME', '专辑') { |v| opts[:album] = v }
        o.on('--duration SECONDS', Float, '时长（秒）') { |v| opts[:duration] = v }
        o.on('--refresh', '忽略缓存重新抓取') { opts[:refresh] = true }
      end
      parser.parse!(@argv)

      config = config_with(opts)
      library = library_with(config, opts)
      track = resolve_track(opts)
      return 1 if track.nil?

      puts "  歌曲：#{track.display}"
      fallback_notice
      song = library.build(track, translate: opts.fetch(:translate, true), refresh: opts[:refresh],
                                  on_status: progress_printer)
      puts "  来源：#{song.source}" if song.source
      unless song.ready?
        warn "  ✕ #{song.message}"
        return 1
      end
      puts "  翻译：#{song.bilingual? ? song.translator_name : "未翻译"}"
      puts
      song.lines.each_with_index do |line, i|
        zh = song.translation_at(i)
        puts format('  %s %-40s %s', Lrc.timestamp(line.time), line.text, zh)
      end
      0
    end

    # ---------------- doctor ---------------- #

    def cmd_doctor
      config = Config.new
      ok = true

      puts "\n  am-lyrics #{VERSION} · 环境自检\n\n"

      puts "  Ruby            #{RUBY_VERSION}"
      puts "  macOS           #{`sw_vers -productVersion`.strip}"
      puts "  配置            #{config.path}"
      puts "  缓存            #{Config.cache_dir}"
      puts

      if AppleMusic.installed?
        puts '  ✓ 找到 Music.app'
      else
        puts '  ✕ 没找到 Music.app'
        ok = false
      end

      if Native.supported?
        puts '  ✓ 原生零轮询广播监听 & 置顶悬浮窗可用（Swift）'
      else
        puts '  ! 未检测到 swiftc，将使用传统 osascript 轮询模式'
      end

      begin
        track = AppleMusic.new.read
        if track.stopped?
          puts '  ✓ 能读取 Music.app（当前没在播放）'
        else
          puts "  ✓ 能读取 Music.app → 正在播放：#{track.display}"
        end
      rescue TimeoutError => e
        puts "  ! 读取超时：#{e.message.lines.first.to_s.strip}"
        puts '    Music.app 可能正忙（切歌 / 蓝牙重连），过一会儿再试。'
      rescue AutomationDenied
        puts '  ✕ 没有「自动化」权限'
        puts
        puts AppleMusic::HINT.gsub(/^/, '      ')
        ok = false
      end

      begin
        rec = Lrclib.new.search('夜に駆ける', 'YOASOBI').first
        if rec
          puts "  ✓ LRCLIB 可用（测试命中：#{rec['artistName']} - #{rec['trackName']}）"
        else
          puts '  ✕ LRCLIB 连不上或没返回结果'
          ok = false
        end
      rescue StandardError => e
        puts "  ✕ LRCLIB 请求失败：#{e.message}"
        ok = false
      end

      translator = Translator.new(config)
      key_ok = translator.available?
      if key_ok
        puts "  ✓ 翻译后端：#{translator.name}（#{translator.lang_name}）"
      else
        puts "  ! 翻译后端 #{translator.name} 没有 Key"
        puts
        puts translator.unavailable_reason.gsub(/^/, '      ')
      end

      puts
      summary =
        if !ok
          '  有项目没通过，按上面的提示处理。'
        elsif !key_ok
          '  除了翻译 Key，其他都没问题。可以先用 `--translator mymemory` 跑起来。'
        else
          '  一切就绪，运行 `am-lyrics sync` 开始。'
        end
      puts summary
      puts
      0
    end

    # ---------------- config ---------------- #

    def cmd_config
      config = Config.new
      sub = @argv.shift
      case sub
      when nil, 'show'
        puts JSON.pretty_generate(config.to_h)
        warn "\n  # 配置文件：#{config.path}"
      when 'path'
        puts config.path
      when 'set'
        key = @argv.shift
        value = @argv.shift
        abort '  用法：am-lyrics config set <key> <value>' if key.nil? || value.nil?

        config.set(key, value)
        shown = key == 'api_key' ? masked(value) : value
        puts "  ✓ #{key} = #{shown}"
      when 'unset'
        key = @argv.shift
        abort '  用法：am-lyrics config unset <key>' if key.nil?

        config.unset(key)
        puts "  ✓ 已恢复默认：#{key}"
      when 'env'
        puts "  DEEPSEEK_API_KEY=#{ENV['DEEPSEEK_API_KEY'] ? '已设置' : '(未设置)'}"
        puts "  OPENAI_API_KEY=#{ENV['OPENAI_API_KEY'] ? '已设置' : '(未设置)'}"
      else
        warn "  未知子命令：#{sub}"
        return 1
      end
      0
    end

    # ---------------- cache ---------------- #

    def cmd_cache
      sub = @argv.shift || 'status'
      case sub
      when 'status', 'info'
        %w[songs translations art].each do |dir_name|
          dir = File.join(Config.cache_dir, dir_name)
          files = Dir.exist?(dir) ? Dir[File.join(dir, '*')].select { |f| File.file?(f) } : []
          bytes = files.sum { |f| File.size(f) rescue 0 }
          puts format('  %-14s %4d 个文件   %6.2f MB', dir_name, files.size, bytes / 1_048_576.0)
        end
        puts "\n  提示：运行 `am-lyrics cache slim` 可批量无感压缩存量封面缓存。"
      when 'slim'
        puts '  正在压缩存量专辑封面缓存（720px JPEG）…'
        stats = Library.slim_artwork_cache
        saved = [stats[:before_bytes] - stats[:after_bytes], 0].max
        puts format('  ✓ 共扫描 %d 张封面，瘦身 %d 张：%.2f MB → %.2f MB（节省 %.2f MB）',
                    stats[:total], stats[:slimmed],
                    stats[:before_bytes] / 1_048_576.0, stats[:after_bytes] / 1_048_576.0,
                    saved / 1_048_576.0)
      else
        warn "  用法：am-lyrics cache [status | slim]"
        return 1
      end
      0
    end

    # ---------------- 内部工具 ---------------- #

    private

    def add_common(parser, opts)
      parser.on('--translator NAME', '翻译后端：deepseek/openai/mymemory/none') { |v| opts[:translator] = v }
      parser.on('--model NAME', '模型名') { |v| opts[:model] = v }
      parser.on('--key KEY', 'API Key') { |v| opts[:key] = v }
      parser.on('--base-url URL', 'OpenAI 兼容接口地址') { |v| opts[:base_url] = v }
      parser.on('--lang LANG', '目标语言，默认 zh-CN') { |v| opts[:lang] = v }
      parser.on('--no-translate', '不翻译，只显示日文') { opts[:translate] = false }
      parser.on('--no-artwork', '不提取专辑封面（少占用 Music.app）') { opts[:no_artwork] = true }
      parser.on('--no-native', '禁用原生零轮询广播监听，回退到轮询模式') { opts[:no_native] = true }
      parser.on('--poll SECONDS', Float, '读取 Music.app 的间隔，默认 1.0') { |v| opts[:poll] = v }
      parser.on('-v', '--verbose', '打印调试信息') { opts[:verbose] = true }
    end

    # --demo 且没有配 key 时，自动切到免费后端，否则演示只有日文没意思
    def demo_defaults(config, opts)
      return unless opts[:demo]
      return if opts[:translator]
      return unless config.api_key.to_s.empty?

      opts[:translator] = 'mymemory'
      config['translator'] = 'mymemory'
    end

    def config_with(opts)
      config = Config.new
      config['translator'] = opts[:translator] if opts[:translator]
      config['model'] = opts[:model] if opts[:model]
      config['base_url'] = opts[:base_url] if opts[:base_url]
      config['target_lang'] = opts[:lang] if opts[:lang]
      config['api_key'] = opts[:key] if opts[:key]
      apply_translator_fallback(config, opts)
      config['artwork'] = false if opts[:no_artwork]
      config['poll'] = opts[:poll] if opts[:poll]
      config
    end

    # 没配 Key 又没指定后端时，自动退到免费机翻，保证「零配置也能用」
    def apply_translator_fallback(config, opts)
      @fallback_notice = false
      return if opts[:translator]
      return if opts[:translate] == false
      return if %w[mymemory none].include?(config.translator)
      return unless config.api_key.to_s.empty?

      config['translator'] = 'mymemory'
      @fallback_notice = true
    end

    def fallback_notice
      return unless @fallback_notice

      puts '  提示：还没配置翻译 API Key，这次用免费机翻。想要翻译得更自然：'
      puts '        am-lyrics config set api_key sk-xxxx（或双击「配置翻译Key.command」）'
      puts
    end

    def library_with(config, opts)
      Library.new(config, translator_mode: opts[:translator], model: opts[:model],
                          base_url: opts[:base_url], key: opts[:key], lang: opts[:lang],
                          log: logger(opts))
    end

    def logger(opts)
      return nil unless opts[:verbose]

      ->(msg) { warn "  · #{msg}" }
    end

    def say_welcome(config, _opts)
      warn "  am-lyrics #{VERSION} · 翻译后端 #{config.translator} · 目标语言 #{config['target_lang']}"
    end

    def progress_printer
      lambda do |status, extra|
        case status
        when :searching then print '  正在找歌词…'
        when :translating
          done, total = extra
          print "\r  正在翻译 #{done}/#{total}…" if done && total
        when :ready then puts "\r  完成。          "
        when :not_found then puts "\r  没找到歌词。"
        when :no_translator then puts "\r  找到歌词，但没有翻译服务。"
        end
        $stdout.flush
      end
    end

    # 优先用命令行参数，其次读 Apple Music 当前曲目
    def resolve_track(opts)
      if opts[:track]
        return Track.new(state: 'playing', name: opts[:track], artist: opts[:artist].to_s,
                         album: opts[:album].to_s, duration: opts[:duration].to_f,
                         position: 0, at: Process.clock_gettime(Process::CLOCK_MONOTONIC))
      end

      track = AppleMusic.new.read
      if track.stopped?
        warn '  Music.app 没有在播放，请用 --track/--artist 手动指定。'
        return nil
      end
      track
    rescue AutomationDenied => e
      warn e.message
      nil
    end

    def fmt_time(seconds)
      s = [seconds.to_f, 0].max.round
      format('%02d:%02d', s / 60, s % 60)
    end

    def masked(value)
      s = value.to_s
      s.length <= 8 ? '*' * s.length : "#{s[0, 4]}…#{s[-4..]}"
    end
  end
end
