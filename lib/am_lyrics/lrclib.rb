# frozen_string_literal: true

require 'net/http'
require 'openssl'
require 'uri'
require 'json'

module AmLyrics
  # LRCLIB（https://lrclib.net）：开放、免注册、带时间轴的歌词库。
  # 日文歌覆盖率不错，而且返回的是标准 LRC，天然和播放进度对齐。
  class Lrclib
    BASE = 'https://lrclib.net/api'
    UA = "am-lyrics/#{VERSION} (https://github.com/am-lyrics)"

    class Error < StandardError; end

    KANA = /[\u3040-\u30FF]/              # 平假名 / 片假名
    HAN  = /[\u3400-\u4DBF\u4E00-\u9FFF]/ # 汉字
    ALPHA = /[A-Za-z]/

    INST_TITLE = /(?:^|[\s\-–—(（\[【])(inst(rumental|rumantal)?|off\s*vocal|karaoke|伴奏)(?:$|[\s\-–—)）\]】])/i.freeze
    END_MARKER = /^\s*(?:\[\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?\])+\s*$/.freeze

    def initialize(log: nil)
      @log = log
    end

    # 主入口：给一个 Track，返回匹配度最高的歌词记录（Hash）或 nil。
    # exclude_ids / exclude_hashes 用于「重新查找歌词」时跳过当前不准的版本，切换到下一条候选。
    def best_for(track, allow_unsynced: false, exclude_ids: [], exclude_hashes: [])
      exact = get_exact(track.name, track.artist, track.album, track.duration)
      if exclude_ids.empty? && exclude_hashes.empty? && high_confidence_exact?(exact, track)
        log "LRCLIB 精确命中：#{exact['artistName']} - #{exact['trackName']} (#{format('%.0fs', exact['duration'].to_f)})"
        return exact
      end

      candidates = []
      candidates << exact if exact
      candidates.concat(search(track.name, track.artist, track.duration))
      stripped = undecorated(track.name)
      stripped_artist = undecorated(track.artist)
      if stripped != track.name || stripped_artist != track.artist
        candidates.concat(search(stripped, stripped_artist, track.duration))
      end

      candidates.compact!
      candidates.uniq! { |c| c['id'] || [c['trackName'], c['artistName'], c['duration']] }

      usable = candidates.reject { |c| c['instrumental'] }
      usable = usable.select { |c| synced?(c) || allow_unsynced }
      return nil if usable.empty?

      # 日语歌里，LRCLIB 上常有人上传「罗马音 / 发音版」。只要同一首歌有带假名的原文，
      # 就把纯拉丁字母的那些丢掉，免得把发音当成歌词。
      native = usable.reject { |c| romanized?(c) }
      if native.any? && native.size < usable.size
        log "跳过 #{usable.size - native.size} 条罗马音/发音版歌词，改用日文原文"
        usable = native
      end

      scored = usable.map { |c| [score(c, track), c] }
      scored.sort_by! { |s, _| -s }

      if exclude_ids.any? || exclude_hashes.any?
        alt = scored.reject do |_, c|
          exclude_ids.include?(c['id']) || exclude_hashes.include?(lyrics_fingerprint(c))
        end
        scored = alt if alt.any?
      end

      best_score, best = scored.first
      log "LRCLIB 命中：id=#{best['id']} #{best['artistName']} - #{best['trackName']} [#{best['albumName']}] (#{format('%.0fs', best['duration'].to_f)}) 评分 #{best_score.round(1)}"
      best
    end

    def search(track_name, artist_name = nil, _duration = nil)
      return [] if track_name.to_s.strip.empty?

      params = { 'track_name' => track_name.to_s }
      params['artist_name'] = artist_name.to_s unless artist_name.to_s.strip.empty?
      res = request("#{BASE}/search?#{URI.encode_www_form(params)}")
      res.is_a?(Array) ? res : []
    rescue Error => e
      log "LRCLIB 搜索失败：#{e.message}"
      []
    end

    def get_exact(track_name, artist_name, album_name, duration)
      return nil if track_name.to_s.strip.empty? || duration.to_f < 5

      params = {
        'track_name' => track_name.to_s,
        'artist_name' => artist_name.to_s,
        'album_name' => album_name.to_s,
        'duration' => duration.to_f.round.to_s
      }
      request("#{BASE}/get?#{URI.encode_www_form(params)}")
    rescue Error
      nil
    end

    def synced?(record)
      record && !record['syncedLyrics'].to_s.strip.empty?
    end

    private

    def log(msg)
      @log&.call(msg)
    end

    def duration_close?(record, track)
      return true unless track.duration.to_f > 5 && record['duration'].to_f > 0

      (record['duration'].to_f - track.duration.to_f).abs <= 2
    end

    def high_confidence_exact?(record, track)
      record && !record['instrumental'] && synced?(record) && !romanized?(record) &&
        !unwanted_instrumental_title?(record, track) && has_end_markers?(record) &&
        exact_case?(record['trackName'], track.name) && duration_close?(record, track)
    end

    def has_end_markers?(record)
      record['syncedLyrics'].to_s.match?(END_MARKER)
    end

    def exact_case?(candidate, target)
      t = target.to_s.strip
      !t.empty? && candidate.to_s.strip == t
    end

    def unwanted_instrumental_title?(record, track)
      record['trackName'].to_s.match?(INST_TITLE) && !track.name.to_s.match?(INST_TITLE)
    end

    def lyrics_fingerprint(record)
      record['syncedLyrics'].to_s.gsub(/\s+/, '')
    end

    def lyrics_text(record)
      synced = record['syncedLyrics'].to_s
      synced.strip.empty? ? record['plainLyrics'].to_s : synced
    end

    # 纯罗马音 / 发音稿：没有假名、基本没有汉字，几乎全是拉丁字母
    def romanized?(record)
      text = lyrics_text(record)
      return false if text.strip.empty?

      text.scan(KANA).empty? && text.scan(HAN).size <= 1 && text.scan(ALPHA).size > 20
    end

    def score(record, track)
      s = 0.0
      s += 300.0 if synced?(record)
      s += 100.0 unless record['plainLyrics'].to_s.strip.empty?
      # 带空行结束时间戳的 LRC 几乎都源自官方流媒体时间轴，比手打/爬虫抓取的野生轴准得多
      s += 30.0 if has_end_markers?(record)

      if track.duration.to_f > 5 && record['duration'].to_f > 0
        diff = (record['duration'].to_f - track.duration.to_f).abs
        s -= diff * 6.0
        s -= 400.0 if diff > 12
        s += 40.0 if diff <= 2
      end

      s += name_score(record['trackName'], track.name, 95.0)
      s += name_score(record['artistName'], track.artist, 95.0)
      s += name_score(record['albumName'], track.album, 22.0)
      # 大小写与原曲元数据完全一致（如 "BLACK SHOUT" / "Roselia"）优于全小写爬虫稿（"black shout"）
      s += 12.0 if track.name.to_s.match?(/[A-Z]/) && exact_case?(record['trackName'], track.name)
      s += 12.0 if track.artist.to_s.match?(/[A-Z]/) && exact_case?(record['artistName'], track.artist)
      s -= 200.0 if record['instrumental']
      s -= 350.0 if unwanted_instrumental_title?(record, track)
      s
    end

    def name_score(a, b, weight)
      x = key(a)
      y = key(b)
      return 0.0 if x.empty? || y.empty?
      return weight if x == y

      ux = key(undecorated(a))
      uy = key(undecorated(b))
      return weight * 0.9 if !ux.empty? && ux == uy
      return weight * 0.55 if x.include?(y) || y.include?(x)

      0.0
    end

    def key(str)
      str.to_s.unicode_normalize(:nfkc).downcase.gsub(/[^\p{Alnum}]+/, '')
    end

    # 去掉「(feat. xxx)」「- EP」「- Single」「- Remastered 2011」「【MV】」这类后缀，提高命中率
    def undecorated(str)
      s = str.to_s.unicode_normalize(:nfkc)
      s = s.gsub(/[（(\[【][^）)\]】]{0,40}[）)\]】]/, ' ')
      s = s.gsub(/\b(feat|ft)\.?\s.*\z/i, ' ')
      s = s.gsub(/\s*[-–—]\s*(ep|single|remaster(ed)?|live|mv|m\/v|official.*|single version|acoustic|inst\.?)\b.*\z/i, ' ')
      s.gsub(/\s+/, ' ').strip
    end

    def request(url)
      uri = URI(url)
      attempts = 0
      loop do
        attempts += 1
        begin
          res = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                                                   open_timeout: 6, read_timeout: 15) do |http|
            req = Net::HTTP::Get.new(uri)
            req['User-Agent'] = UA
            req['Accept'] = 'application/json'
            http.request(req)
          end
          return JSON.parse(res.body) if res.is_a?(Net::HTTPSuccess)
          return nil if res.is_a?(Net::HTTPNotFound)

          raise Error, "HTTP #{res.code}"
        rescue Error, Errno::ECONNREFUSED, Errno::ETIMEDOUT, SocketError, IOError,
               OpenSSL::SSL::SSLError => e
          raise Error, e.message if attempts >= 3
        end
        sleep(0.6 * attempts)
      end
    end
  end
end
