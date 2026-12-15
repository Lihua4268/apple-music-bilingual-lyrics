# frozen_string_literal: true

require 'json'
require 'digest'
require 'fileutils'

module AmLyrics
  Song = Struct.new(:track, :lines, :translations, :source, :status, :message, :translator_name, keyword_init: true) do
    def ready?
      status == :ready
    end

    def bilingual?
      translations && translations.any? { |t| !t.to_s.strip.empty? }
    end

    def line_at(position)
      idx = Lrc.match_index(lines, position)
      idx >= 0 ? lines[idx] : nil
    end

    def translation_at(index)
      return '' unless translations && index && index >= 0

      translations[index].to_s
    end

    def lrc_text(style: 'inline')
      Lrc.render(lines, translations: translations, style: style,
                       meta: { 'ti' => track.name, 'ar' => track.artist, 'al' => track.album })
    end
  end

  # 歌词 + 译文的缓存层：同一首歌只抓一次、只翻一次。
  class Library
    CACHE_TTL = 30 * 24 * 3600

    attr_reader :translator

    def initialize(config, opts = {})
      @config = config
      @log = opts[:log]
      @translator = opts[:translator] || Translator.new(
        config,
        translator: opts[:translator_mode],
        model: opts[:model],
        base_url: opts[:base_url],
        key: opts[:key],
        lang: opts[:lang],
        log: @log
      )
      @lyrics_dir = File.join(Config.cache_dir, 'songs')
      @trans_dir = File.join(Config.cache_dir, 'translations')
      FileUtils.mkdir_p(@lyrics_dir)
      FileUtils.mkdir_p(@trans_dir)
      @lrclib = Lrclib.new(log: @log)
    end

    # status 回调参数：
    #   :searching   —— 开始找歌词
    #   :translating —— 开始翻译，第二参数为 [已完成, 总数]
    #   :ready / :not_found / :no_translator
    def build(track, translate: true, on_status: nil, allow_unsynced: false, refresh: false,
              exclude_ids: [], exclude_hashes: [])
      report = ->(s, extra = nil) { on_status&.call(s, extra) }

      report.call(:searching)
      record = find_record(track, refresh: refresh, exclude_ids: exclude_ids, exclude_hashes: exclude_hashes)
      if record.nil?
        return Song.new(track: track, lines: [], translations: [], source: nil,
                        status: :not_found, message: 'LRCLIB 上没有找到这首歌的歌词',
                        translator_name: @translator.name)
      end

      raw = record['syncedLyrics'].to_s
      if raw.strip.empty?
        return Song.new(track: track, lines: [], translations: [], source: record_source(record),
                        status: :not_found, message: '只找到纯文本歌词，没有时间轴',
                        translator_name: @translator.name) unless allow_unsynced

        raw = synthesize_lrc(record, track)
      end

      lines = Lrc.parse(raw)
      if lines.empty?
        return Song.new(track: track, lines: [], translations: [], source: record_source(record),
                        status: :not_found, message: '歌词解析失败（时间轴为空）',
                        translator_name: @translator.name)
      end

      translations = []
      if translate
        if @translator.available?
          report.call(:translating, [0, lines.count { |l| !l.text.to_s.strip.empty? }])
          translations = translations_for(track, lines, refresh: refresh) do |done, total|
            report.call(:translating, [done, total])
          end
          report.call(:ready)
        else
          report.call(:no_translator)
        end
      else
        report.call(:ready)
      end

      Song.new(track: track, lines: lines, translations: translations,
               source: record_source(record), status: :ready,
               message: nil, translator_name: @translator.name)
    end

    def find_record(track, refresh: false, exclude_ids: [], exclude_hashes: [])
      path = cache_path_for(track)
      cached = read_cache(path)
      return cached['record'] if cached && !refresh && fresh?(cached)

      ex_ids = Array(exclude_ids).compact
      ex_hashes = Array(exclude_hashes).compact
      if refresh && cached && cached['record'].is_a?(Hash)
        prev = cached['record']
        ex_ids |= [prev['id']].compact
        fp = prev['syncedLyrics'].to_s.gsub(/\s+/, '')
        ex_hashes |= [fp] unless fp.empty?
      end

      record = @lrclib.best_for(track, exclude_ids: ex_ids, exclude_hashes: ex_hashes)
      write_cache(path, 'record' => record, 'at' => Time.now.to_i) if record
      record
    end

    # 缓存规则：
    #   · 整首都译好了 → 直接用缓存；
    #   · 只译了一部分（某批请求失败 / 中途切歌）→ 先把已有的显示出来，只补缺的那几行。
    # 以前「有任何一个元素」就整份写缓存（[""] 也算），一次失败就永远缺译文。
    def translations_for(track, lines, start_index: 0, refresh: false, on_chunk: nil, cancel: nil)
      texts = lines.map { |l| l.text.to_s }
      path = File.join(@trans_dir, "#{digest(texts.join("\n"), @translator.mode, @translator.model, @config['target_lang'])}.json")
      wanted = (0...texts.size).reject { |i| texts[i].strip.empty? }
      total = wanted.size

      result = Array.new(texts.size, '')
      cached = refresh ? nil : read_cache(path)
      if cached && cached['translations'].is_a?(Array) && cached['translations'].size == texts.size
        cached['translations'].each_with_index { |t, i| result[i] = t.to_s }
      end

      missing = wanted.select { |i| result[i].strip.empty? }
      have = total - missing.size
      if have.positive?
        on_chunk&.call((0...texts.size).to_a, result.dup)
        yield(have, total) if block_given?
      end
      return result if missing.empty?

      log "需要翻译 #{missing.size}/#{total} 行" if have.positive?
      # 已经有译文的行传空串进去，翻译器会自动跳过它们
      todo = texts.each_with_index.map { |t, i| missing.include?(i) ? t : '' }
      # 每到一批就记进 result：就算后面出错 / 被取消，已经花钱译好的也能落盘
      collect = lambda do |indices, values|
        indices.each_with_index { |idx, j| result[idx] = values[j].to_s unless values[j].to_s.strip.empty? }
        on_chunk&.call(indices, values)
      end
      begin
        fresh = @translator.translate(
          todo,
          title: track.name,
          artist: track.artist,
          start_index: start_index,
          cancel: cancel,
          on_chunk: collect,
          on_progress: lambda { |done, _all|
            yield(have + done, total) if block_given?
          }
        )
        fresh.each_with_index { |t, i| result[i] = t.to_s if missing.include?(i) && !t.to_s.strip.empty? }
      ensure
        if result.any? { |t| !t.to_s.strip.empty? }
          write_cache(path, 'translations' => result, 'at' => Time.now.to_i,
                            'model' => @translator.model, 'lang' => @config['target_lang'])
        end
      end
      log "翻译完成：#{wanted.count { |i| !result[i].strip.empty? }}/#{total} 行"
      result
    end

    # 在网页上双击微调某句译文后，直接写回本地译文缓存，下次播放永久生效
    def update_translation(_track, lines, index, new_text)
      idx = index.to_i
      return nil if lines.nil? || idx.negative? || idx >= lines.size

      texts = lines.map { |l| l.text.to_s }
      path = File.join(@trans_dir, "#{digest(texts.join("\n"), @translator.mode, @translator.model, @config['target_lang'])}.json")
      cached = read_cache(path)
      arr = if cached && cached['translations'].is_a?(Array) && cached['translations'].size == texts.size
              cached['translations'].map(&:to_s)
            else
              Array.new(texts.size, '')
            end
      arr[idx] = new_text.to_s.strip
      write_cache(path, 'translations' => arr, 'at' => Time.now.to_i,
                        'model' => @translator.model, 'lang' => @config['target_lang'])
      arr
    end

    # 存量封面缓存批量瘦身：将历史超过阈值的百万字节原图无感缩至 720px JPEG
    def self.slim_artwork_cache(max_bytes: 250_000)
      art_dir = File.join(Config.cache_dir, 'art')
      files = Dir.exist?(art_dir) ? Dir[File.join(art_dir, '*.img')].sort : []
      before_total = 0
      after_total = 0
      slimmed = 0

      files.each do |path|
        sz = File.size(path) rescue next
        before_total += sz
        if sz <= max_bytes && web_jpeg_or_webp?(path)
          after_total += sz
          next
        end

        out = "#{path}.slim.jpg"
        ok = system('sips', '-Z', '720', '-s', 'format', 'jpeg', '-s', 'formatOptions', '82',
                    path, '--out', out, out: File::NULL, err: File::NULL)
        new_sz = (ok && File.exist?(out)) ? File.size(out) : 0
        if new_sz > 512 && new_sz < sz
          FileUtils.mv(out, path)
          after_total += new_sz
          slimmed += 1
        else
          FileUtils.rm_f(out)
          after_total += sz
        end
      end

      { total: files.size, slimmed: slimmed, before_bytes: before_total, after_bytes: after_total }
    end

    def self.web_jpeg_or_webp?(path)
      head = File.binread(path, 12).to_s.bytes
      head[0, 2] == [0xFF, 0xD8] || (head[0, 4] == [0x52, 0x49, 0x46, 0x46] && head[8, 4] == [0x57, 0x45, 0x42, 0x50])
    rescue StandardError
      false
    end

    private

    def log(msg)
      @log&.call(msg)
    end

    def record_source(_record)
      'LRCLIB'
    end

    def synthesize_lrc(record, track)
      body = record['plainLyrics'].to_s.split(/\r?\n/).reject(&:empty?)
      return '' if body.empty?

      step = track.duration.to_f > 10 ? track.duration.to_f / body.size : 4.0
      body.each_with_index.map { |l, i| "#{Lrc.timestamp(i * step)}#{l}" }.join("\n")
    end

    def cache_path_for(track)
      key = [track.name, track.artist, track.duration.to_f.round].join('|')
      File.join(@lyrics_dir, "#{Digest::SHA1.hexdigest(key)}.json")
    end

    def digest(*parts)
      Digest::SHA1.hexdigest(parts.join("\u0000"))
    end

    def fresh?(cached)
      at = cached['at'].to_i
      at > 0 && (Time.now.to_i - at) < CACHE_TTL
    end

    def read_cache(path)
      return nil unless File.exist?(path)

      JSON.parse(File.read(path))
    rescue JSON::ParserError, Errno::ENOENT
      nil
    end

    def write_cache(path, data)
      FileUtils.mkdir_p(File.dirname(path))
      tmp = "#{path}.tmp"
      File.write(tmp, JSON.generate(data))
      File.rename(tmp, path)
    end
  end
end
