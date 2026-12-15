# frozen_string_literal: true

require 'digest'
require 'fileutils'
require 'json'

module AmLyrics
  # 编译并管理 macOS 原生 Swift 伴侣进程（am-companion）：
  #   1. watch —— 监听 com.apple.Music.playerInfo 系统广播，零轮询、毫秒级获知切歌/播放/暂停；
  #   2. gui   —— 原生置顶无边框 WKWebView 毛玻璃悬浮歌词窗 + macOS 菜单栏 ♪ 控制器（支持鼠标穿透）。
  module Native
    SOURCE = File.join(__dir__, 'native', 'am_companion.swift')
    @swiftc_ok = nil

    class << self
      def supported?
        RUBY_PLATFORM.include?('darwin') && File.exist?(SOURCE) && swiftc_available?
      end

      def swiftc_available?
        return @swiftc_ok unless @swiftc_ok.nil?

        @swiftc_ok = system('which', 'swiftc', out: File::NULL, err: File::NULL)
      end

      # 按源码哈希缓存编译产物到 ~/.am-lyrics/bin/，首次约 3~5 秒，之后 0 秒复用
      def ensure_binary(log: nil)
        return nil unless supported?

        bin_dir = File.join(Config.home, 'bin')
        sha = Digest::SHA1.hexdigest(File.read(SOURCE))[0, 12]
        target = File.join(bin_dir, "am-companion-#{sha}")
        return target if File.executable?(target)

        FileUtils.mkdir_p(bin_dir)
        log&.call('首次编译 macOS 原生悬浮窗与零轮询监听组件…')
        tmp = "#{target}.tmp.#{Process.pid}"
        ok = system('swiftc', '-O', '-swift-version', '5', SOURCE, '-o', tmp,
                    out: File::NULL, err: File::NULL)
        if ok && File.exist?(tmp)
          File.chmod(0o755, tmp)
          FileUtils.mv(tmp, target)
          # 清理旧版本编译缓存
          Dir[File.join(bin_dir, 'am-companion-*')].each do |old|
            FileUtils.rm_f(old) unless old == target
          end
          target
        else
          FileUtils.rm_f(tmp)
          nil
        end
      rescue StandardError
        nil
      end

      # 启动零轮询通知监听子进程；父进程退出时 stdin 关闭，子进程自动退出。
      # 每收到一次 Music.app 广播就回调 yield(Hash)。返回 watcher 控制哈希或 nil。
      def start_watcher(log: nil, &on_event)
        bin = ensure_binary(log: log)
        return nil unless bin

        in_r, in_w = IO.pipe
        out_r, out_w = IO.pipe
        pid = Process.spawn(bin, 'watch', in: in_r, out: out_w, err: File::NULL)
        in_r.close
        out_w.close

        thread = Thread.new do
          begin
            out_r.each_line do |line|
              data = JSON.parse(line.strip) rescue nil
              on_event&.call(data) if data.is_a?(Hash) && data['event'] == 'playerInfo'
            end
          rescue IOError, Errno::EBADF
            nil
          ensure
            out_r.close unless out_r.closed?
          end
        end
        thread.abort_on_exception = false

        { pid: pid, stdin: in_w, stdout: out_r, thread: thread }
      rescue StandardError
        nil
      end

      def stop_watcher(watcher)
        return unless watcher

        watcher[:stdin]&.close unless watcher[:stdin]&.closed?
        if watcher[:pid]
          begin
            Process.kill('TERM', watcher[:pid])
            Process.waitpid(watcher[:pid], Process::WNOHANG)
          rescue StandardError
            nil
          end
        end
      end

      # 启动原生置顶悬浮歌词窗 + 菜单栏控制器。
      # watch_stdin: true 时随当前终端进程一同退出；false 时作为独立悬浮窗运行。
      def spawn_gui(url, watch_stdin: false, log: nil)
        bin = ensure_binary(log: log)
        return nil unless bin

        args = [bin, 'gui', url.to_s]
        if watch_stdin
          in_r, in_w = IO.pipe
          args << '--watch-stdin'
          pid = Process.spawn(*args, in: in_r, out: File::NULL, err: File::NULL)
          in_r.close
          { pid: pid, stdin: in_w }
        else
          pid = Process.spawn(*args, in: File::NULL, out: File::NULL, err: File::NULL)
          Process.detach(pid)
          { pid: pid, stdin: nil }
        end
      rescue StandardError
        nil
      end
    end
  end
end
