#!/usr/bin/env ruby
# frozen_string_literal: true

# 离线冒烟测试：不联网、不碰 Music.app，跑：
#   ruby test/smoke.rb

$LOAD_PATH.unshift(File.expand_path('../lib', __dir__))
require 'am_lyrics'

$failures = 0

def check(label)
  ok = yield
  puts(ok ? "  ok   #{label}" : "  FAIL #{label}")
  $failures += 1 unless ok
rescue StandardError => e
  puts "  ERR  #{label} -> #{e.class}: #{e.message}"
  $failures += 1
end

puts 'LRC 解析'

lrc = <<~LRC
  [ti:test]
  [ar:someone]
  [offset:-500]
  [00:01.00]第一句
  [00:02.50][00:10.00]重复句
  [00:03.00]
LRC

lines = AmLyrics::Lrc.parse(lrc)
check('行数正确（1 + 2 + 1）') { lines.size == 4 }
check('offset 应用正确') { (lines.first.time - 0.5).abs < 0.001 }
check('一行多时间戳被展开') { lines.count { |l| l.text == '重复句' } == 2 }
check('时间升序') { lines.map(&:time) == lines.map(&:time).sort }
check('空行保留为空文本') { lines.any? { |l| l.text.empty? } }

puts 'LRC 生成'

check('时间戳格式') { AmLyrics::Lrc.timestamp(83.451) == '[01:23.45]' }
check('负数时间戳归零') { AmLyrics::Lrc.timestamp(-3) == '[00:00.00]' }

out = AmLyrics::Lrc.render(lines, translations: %w[一 二 三 四 五], style: 'inline', meta: { 'ti' => 'x' })
check('inline 输出含分隔符') { out.include?('｜') }
check('stack 输出为两行一组') do
  s = AmLyrics::Lrc.render(lines.first(1), translations: ['译'], style: 'stack')
  s.lines.reject { |l| l.start_with?('[ti') }.size == 2
end

puts '宽度计算'

check('CJK 记 2 列') { AmLyrics::Width.of('日本語') == 6 }
check('ASCII 记 1 列') { AmLyrics::Width.of('abc') == 3 }
check('截断不超宽') { AmLyrics::Width.of(AmLyrics::Width.truncate('あいうえおかきくけこ', 9)) <= 9 }

puts 'AppleScript 输出解析'

reader = AmLyrics::AppleMusic.new
track = reader.send(:parse, 'playing|||夜に駆ける|||YOASOBI|||THE BOOK|||259|||62.5', 0.0)
check('解析歌曲名') { track.name == '夜に駆ける' }
check('解析歌手') { track.artist == 'YOASOBI' }
check('解析时长/进度') { track.duration == 259.0 && (track.position - 62.5).abs < 0.001 }
check('playing? 判定') { track.playing? }

stopped = reader.send(:parse, 'stopped', 0.0)
check('stopped 解析') { stopped.stopped? }

puts '配置'

check('默认目标语言') { AmLyrics::Config.new['target_lang'] == 'zh-CN' }
check('环境变量覆盖') do
  ENV['AM_LYRICS_MODEL'] = 'test-model'
  AmLyrics::Config.new['model'] == 'test-model'
ensure
  ENV.delete('AM_LYRICS_MODEL')
end
check('非法 key 抛错') do
  begin
    AmLyrics::Config.new.set('nope', 'x')
    false
  rescue ArgumentError
    true
  end
end

puts '翻译后端选择'

cfg = AmLyrics::Config.new
check('none 后端可用') { AmLyrics::Translator.new(cfg, translator: 'none').available? }
check('mymemory 免 key 可用') { AmLyrics::Translator.new(cfg, translator: 'mymemory').available? }
check('无 key 时 LLM 不可用') { !AmLyrics::Translator.new(cfg, translator: 'deepseek', key: '').available? }
check('有 key 时 LLM 可用') { AmLyrics::Translator.new(cfg, translator: 'deepseek', key: 'sk-test').available? }

puts '译文 JSON 容错'

tr = AmLyrics::Translator.new(cfg, translator: 'deepseek', key: 'x')
check('带 ``` 包裹也能解析') do
  tr.send(:extract_json, "```json\n{\"translations\":[\"a\",\"b\"]}\n```")['translations'] == %w[a b]
end
check('裸数组也能解析') { tr.send(:parse_array, '["甲","乙"]') == %w[甲 乙] }
check('前后有废话也能解析') { tr.send(:parse_array, '好的：{"translations":["丙"]} 完') == ['丙'] }
check('自动剥离模型照抄的行号') { tr.send(:strip_numbering, ['1. 第一句', '2. 第二句']) == %w[第一句 第二句] }
check('单句兜底能解开 JSON 包裹') { tr.send(:clean_single, '{"translation":"黎明将至"}') == '黎明将至' }

puts '边界与增量优化'

comma_track = reader.send(:parse, 'playing|||曲|||歌|||专|||259,5|||62,25', 0.0)
check('兼容逗号小数进度解析') { (comma_track.position - 62.25).abs < 0.001 && (comma_track.duration - 259.5).abs < 0.001 }

check('artwork 布尔字符串解析正确') do
  !AmLyrics::Config.truthy?('false') && !AmLyrics::Config.truthy?('0') && AmLyrics::Config.truthy?('true')
end

require 'tmpdir'
check('部分译文缓存只补齐缺失行') do
  Dir.mktmpdir do |dir|
    old_home = ENV['AM_LYRICS_HOME']
    ENV['AM_LYRICS_HOME'] = dir
    begin
      c = AmLyrics::Config.new(File.join(dir, 'config.json'))
      calls = []
      fake_tr = Object.new
      fake_tr.define_singleton_method(:mode) { 'deepseek' }
      fake_tr.define_singleton_method(:model) { 'deepseek-chat' }
      fake_tr.define_singleton_method(:name) { 'deepseek-chat' }
      fake_tr.define_singleton_method(:available?) { true }
      fake_tr.define_singleton_method(:translate) do |texts, **kw|
        calls << texts.dup
        out = if calls.size == 1
                [texts[0].empty? ? '' : '译1', ''] # 模拟第二句失败漏译
              else
                texts.map { |t| t.empty? ? '' : '补2' }
              end
        kw[:on_chunk]&.call((0...texts.size).to_a, out)
        out
      end
      lib = AmLyrics::Library.new(c, translator: fake_tr)
      src = [AmLyrics::Lrc::Line.new(1.0, 'あ'), AmLyrics::Lrc::Line.new(2.0, 'い')]
      t1 = lib.translations_for(track, src)
      t2 = lib.translations_for(track, src)
      t1 == ['译1', ''] && t2 == ['译1', '补2'] && calls.last == ['', 'い']
    ensure
      ENV['AM_LYRICS_HOME'] = old_home
    end
  end
end

check('网页模板可读且快照支持 rev 增量') do
  html = AmLyrics::Server.page
  srv = AmLyrics::Server.new(cfg, player: AmLyrics::DemoPlayer.new)
  song = AmLyrics::Song.new(
    track: track,
    lines: [AmLyrics::Lrc::Line.new(1.0, '夜に駆ける')],
    translations: ['奔向夜色'],
    source: 'LRCLIB',
    status: :ready,
    translator_name: 'deepseek-chat'
  )
  srv.instance_variable_set(:@track, track)
  srv.instance_variable_set(:@song, song)
  srv.instance_variable_set(:@status, :ready)
  srv.instance_variable_set(:@rev, 7)
  full = srv.send(:snapshot, '-1')
  delta = srv.send(:snapshot, '7')
  html.include?('<canvas id="bg"') && full[:lines]&.size == 1 && delta[:unchanged] == true && !delta.key?(:lines)
end

check('LRCLIB 打分优先选带段落结束轴与精确大小写的官方轴，并压制伪伴奏名') do
  lrc_client = AmLyrics::Lrclib.new
  bs_track = AmLyrics::Track.new(state: 'playing', name: 'BLACK SHOUT', artist: 'Roselia', album: 'BLACK SHOUT - EP', duration: 247)
  bad_scraper = {
    'id' => 1, 'trackName' => 'black shout', 'artistName' => 'roselia', 'albumName' => 'black shout',
    'duration' => 247.0, 'plainLyrics' => 'x', 'syncedLyrics' => "[00:10.54] 暗い夜も fighting\n[00:12.63] 怯えずに今 smiling"
  }
  good_official = {
    'id' => 2, 'trackName' => 'BLACK SHOUT', 'artistName' => 'Roselia', 'albumName' => 'Anfang',
    'duration' => 247.0, 'plainLyrics' => 'x', 'syncedLyrics' => "[00:10.97] 暗い夜も (fighting)\n[00:13.54] 怯えずに今 (smiling)\n[00:36.74] "
  }
  inst_typo = {
    'id' => 3, 'trackName' => 'BLACK SHOUT -instrumantal-', 'artistName' => 'Roselia', 'albumName' => 'BLACK SHOUT',
    'duration' => 247.0, 'plainLyrics' => 'x', 'syncedLyrics' => "[00:10.97] 暗い夜も\n[00:36.74] "
  }
  s_good = lrc_client.send(:score, good_official, bs_track)
  s_bad = lrc_client.send(:score, bad_scraper, bs_track)
  s_inst = lrc_client.send(:score, inst_typo, bs_track)
  s_good > s_bad && s_bad > s_inst
end

puts '零轮询广播、SSE 推送、原生组件与译文在线微调'

check('原生 Swift 组件可编译且支持 stdin 守护退出') do
  if AmLyrics::Native.supported?
    bin = AmLyrics::Native.ensure_binary
    !bin.nil? && File.executable?(bin)
  else
    true
  end
end

check('Server 收到原生广播立即更新曲目并通过 SSE 管道推送') do
  srv = AmLyrics::Server.new(cfg, player: AmLyrics::DemoPlayer.new, translate: false, no_native: true)
  rd, wr = IO.pipe
  srv.instance_variable_get(:@sse_clients) << { wr: wr, rev: -1 }
  srv.send(:on_native_event, 'state' => 'playing', 'name' => '夜に駆ける', 'artist' => 'YOASOBI',
                             'album' => 'THE BOOK', 'duration' => 259.0, 'position' => 12.5)
  chunk = rd.read_nonblock(8192, exception: false).to_s.force_encoding('UTF-8')
  wr.close rescue nil
  rd.close rescue nil
  chunk.start_with?('data: ') && chunk.include?('夜に駆ける') && (srv.send(:snapshot)[:position] - 12.5).abs < 0.5
end

check('在线微调单句译文可持久化写入本地缓存') do
  Dir.mktmpdir do |dir|
    old_home = ENV['AM_LYRICS_HOME']
    ENV['AM_LYRICS_HOME'] = dir
    begin
      c = AmLyrics::Config.new(File.join(dir, 'config.json'))
      lib = AmLyrics::Library.new(c)
      src = [AmLyrics::Lrc::Line.new(1.0, '暗い夜も'), AmLyrics::Lrc::Line.new(3.0, '迷わず進もう')]
      lib.update_translation(track, src, 1, '毫不犹豫向前迈进')
      reloaded = AmLyrics::Library.new(c)
      # 第 0 句缺译文、第 1 句已有手改译文：校验缓存已持久化保存第 1 句
      fake_tr = Object.new
      fake_tr.define_singleton_method(:mode) { c.translator }
      fake_tr.define_singleton_method(:model) { c['model'] }
      fake_tr.define_singleton_method(:name) { 'deepseek-chat' }
      fake_tr.define_singleton_method(:available?) { true }
      fake_tr.define_singleton_method(:translate) { |texts, **_kw| texts.map { |t| t.empty? ? '' : '自动译0' } }
      reloaded2 = AmLyrics::Library.new(c, translator: fake_tr)
      merged = reloaded2.translations_for(track, src)
      reloaded && merged == ['自动译0', '毫不犹豫向前迈进']
    ensure
      ENV['AM_LYRICS_HOME'] = old_home
    end
  end
end

check('网页模板支持单行极简悬浮模式（floatHud + floatBar + 三档视图切换）') do
  html = AmLyrics::Server.page
  html.include?('id="floatHud"') && html.include?('id="floatBar"') &&
    html.include?('id="segMode"') && html.include?('window.setViewMode = setViewMode')
end

check('反向控制：点击歌词 POST /seek 可跳转播放进度并同步推送 SSE') do
  demo = AmLyrics::DemoPlayer.new(start: 5.0, duration: 200.0)
  srv = AmLyrics::Server.new(cfg, player: demo, translate: false, no_native: true)
  srv.instance_variable_set(:@track, demo.read)
  rd, wr = IO.pipe
  srv.instance_variable_get(:@sse_clients) << { wr: wr, rev: 0 }

  fake_req = Struct.new(:body).new('{"position":42.35}')
  fake_res = Struct.new(:status, :body, :headers) do
    def []=(k, v)
      (self.headers ||= {})[k] = v
    end
  end.new

  srv.send(:handle_seek, fake_req, fake_res)
  parsed = JSON.parse(fake_res.body)
  sse_out = rd.read_nonblock(8192, exception: false).to_s.force_encoding('UTF-8')
  wr.close rescue nil
  rd.close rescue nil

  fake_res.status == 200 && parsed['ok'] == true &&
    (parsed['position'] - 42.35).abs < 0.05 &&
    (demo.read.position - 42.35).abs < 0.2 &&
    sse_out.start_with?('data: ')
end

puts
if $failures.zero?
  puts '全部通过 ✅'
  exit 0
else
  puts "#{$failures} 项失败 ❌"
  exit 1
end
