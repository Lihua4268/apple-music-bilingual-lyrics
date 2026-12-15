# frozen_string_literal: true

require 'io/console'

module AmLyrics
  # 按终端宽度截断（CJK 占 2 列）
  module Width
    WIDE = /[\u1100-\u115F\u2E80-\u303E\u3041-\u33FF\u3400-\u4DBF\u4E00-\u9FFF\uA000-\uA4CF\uAC00-\uD7A3\uF900-\uFAFF\uFE30-\uFE6F\uFF00-\uFF60\uFFE0-\uFFE6]/.freeze

    class << self
      def of(str)
        str.each_char.sum { |c| c.match?(WIDE) ? 2 : 1 }
      end

      def truncate(str, max)
        return '' if max <= 0
        return str if of(str) <= max

        out = +''
        used = 0
        str.each_char do |c|
          w = c.match?(WIDE) ? 2 : 1
          break if used + w > max - 1

          out << c
          used += w
        end
        "#{out}…"
      end

      def pad(str, max)
        s = truncate(str, max)
        s + (' ' * [max - of(s), 0].max)
      end
    end
  end

  # 终端里的「同步歌词」视图
  class TerminalView
    ESC = "\e["
    STYLES = {
      header: "#{ESC}1;36m",
      current_ja: "#{ESC}1;97m",
      current_zh: "#{ESC}36m",
      dim: "#{ESC}2m",
      status: "#{ESC}33m",
      bar: "#{ESC}36m",
      err: "#{ESC}31m"
    }.freeze
    RESET = "#{ESC}0m"
    SPINNER = %w[⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏].freeze

    def initialize(out: $stdout, color: nil, context: 3)
      @out = out
      @context = [context.to_i, 0].max
      @color = color.nil? ? out.respond_to?(:tty?) && out.tty? : color
      @last = nil
      @started = false
      @spin = 0
    end

    def start
      return if @started

      @started = true
      @out.print("#{ESC}?25l") if @color
      @out.flush
    end

    def stop
      return unless @started

      @started = false
      @out.print("#{ESC}?25h\n") if @color
      @out.flush
    end

    def spin!
      @spin = (@spin + 1) % SPINNER.size
      SPINNER[@spin]
    end

    # 不带 ANSI 控制符的静态一帧，给 --once / 管道输出用
    def plain_frame(song:, position: 0.0, status: :idle, message: nil, extra: nil)
      cols = terminal_cols
      rows = compose(song: song, position: position, status: status, message: message,
                     extra: extra, cols: cols)
      rows.map { |text, _style| Width.truncate(text.to_s, cols) }
    end

    def draw(song:, position: 0.0, status: :idle, message: nil, extra: nil, force: false)
      cols = terminal_cols
      rows = compose(song: song, position: position, status: status, message: message,
                     extra: extra, cols: cols)
      rows = rows.map { |r| r[1] ? paint(r[0], r[1]) : r[0].to_s }
      rows = rows.map { |r| Width.truncate(r, cols) }

      if @last && @last.size > rows.size
        (rows.size...@last.size).each { |i| rows[i] = '' }
      end

      buf = +"#{ESC}H"
      rows.each { |r| buf << r << "#{ESC}K\r\n" }
      return if !force && buf == @last_buf && @last && @last.size == rows.size

      @last = rows
      @last_buf = buf
      @out.print(buf)
      @out.flush
    end

    private

    def paint(text, style)
      return text unless @color
      return text if text.to_s.empty?

      "#{STYLES[style] || ''}#{text}#{RESET}"
    end

    # 返回 [[text, style], ...]，style 为 nil 时不着色
    def compose(song:, position:, status:, message:, extra:, cols:)
      rows = []
      track = song&.track
      rows << ['', nil]
      rows << ["  ♪ #{track ? track.display : '等待 Apple Music 播放…'}", :header]
      if track
        sub = [track.album, format_time(track.duration)].reject { |s| s.to_s.empty? }.join('  ·  ')
        rows << ["     #{sub}", :dim]
      end
      rows << ['  ' + ('─' * [cols - 4, 8].max), :dim]
      rows << ['', nil]

      idx = -1
      if song&.ready?
        idx = Lrc.match_index(song.lines, position)
        # 空行（间奏）不单独占一行，回退到上一句非空歌词
        show_idx = idx
        show_idx -= 1 while show_idx > 0 && song.lines[show_idx].text.to_s.strip.empty?
        show_idx = -1 if show_idx >= 0 && song.lines[show_idx].text.to_s.strip.empty?

        before = collect(song.lines, show_idx, -1, @context)
        after = collect(song.lines, show_idx, 1, @context)
        cur_line = show_idx >= 0 ? song.lines[show_idx] : nil

        before.each { |l| rows << ["       #{l.text}", :dim] }
        if cur_line
          rows << ["  ▶    #{cur_line.text}", :current_ja]
          zh = song.translation_at(show_idx)
          rows << ["       #{zh}", :current_zh] unless zh.to_s.strip.empty?
        end
        after.each { |l| rows << ["       #{l.text}", :dim] }
        rows << ['', nil]
        @line_no = show_idx >= 0 ? show_idx + 1 : 0
        @line_total = song.lines.size
      else
        @line_no = nil
        rows << [status_row(status, message, extra, cols), :status]
        rows << ['', nil]
      end

      rows << ['  ' + ('─' * [cols - 4, 8].max), :dim]
      rows << ["  #{progress_line(position, track&.duration.to_f, cols)}", :bar]
      rows << ["  #{footer(song, status, extra)}", :dim]
      rows
    end

    # 从 from 往 dir 方向收集 count 句非空歌词
    def collect(lines, from, dir, count)
      out = []
      i = from + dir
      while i >= 0 && i < lines.size && out.size < count
        out << lines[i] unless lines[i].text.to_s.strip.empty?
        i += dir
      end
      out.reverse! if dir.negative?
      out
    end

    def status_row(status, message, extra, cols)
      prefix = "  #{spin!} "
      case status
      when :searching
        "#{prefix}正在找歌词…"
      when :translating
        done, total = extra || [0, 0]
        "#{prefix}正在翻译… #{done}/#{total}"
      when :no_translator
        "#{prefix}找歌词成功，但没有可用的翻译服务"
      when :not_found
        "  ✕ #{message || '没有找到歌词'}"
      when :error
        "  ✕ #{message || '出错了'}"
      when :idle
        '  在 Music.app 里播放一首日语歌，这里会自动跟上'
      else
        "  #{message}"
      end
    end

    def footer(song, status, extra = nil)
      parts = []
      parts << "来源：#{song.source}" if song&.source
      if song&.ready?
        if song.bilingual?
          parts << "翻译：#{song.translator_name}"
          parts << "译文 #{extra}" if extra && !extra.to_s.empty?
        elsif extra && !extra.to_s.empty?
          parts << "翻译中 #{extra}"
        else
          parts << '未翻译 · 配置 api_key 可开启中文'
        end
        parts << "第 #{@line_no}/#{@line_total} 句" if @line_no&.positive?
      end
      parts << 'Ctrl-C 退出'
      Width.truncate(parts.join('   ·   '), 200)
    end

    def progress_line(position, duration, cols)
      pos = [position.to_f, 0.0].max
      dur = duration.to_f
      label = "#{format_time(pos)} / #{format_time(dur)}"
      bar_width = [[cols - 34, 12].max, 60].min
      if dur > 1
        ratio = (pos / dur).clamp(0.0, 1.0)
        filled = (ratio * bar_width).round
        bar = ('━' * filled) + ('─' * (bar_width - filled))
        "#{label}  #{bar}  #{(ratio * 100).round}%"
      else
        "#{label}"
      end
    end

    def format_time(seconds)
      s = [seconds.to_f, 0].max.round
      format('%02d:%02d', s / 60, s % 60)
    end

    def terminal_cols
      w = begin
        IO.console ? IO.console.winsize[1] : nil
      rescue StandardError
        nil
      end
      w ||= ENV['COLUMNS'].to_i
      w = w.to_i
      w < 40 ? 80 : w
    end
  end
end
