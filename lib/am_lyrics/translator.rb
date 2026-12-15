# frozen_string_literal: true

require 'net/http'
require 'uri'
require 'json'
require 'cgi'

module AmLyrics
  class TranslationError < StandardError; end
  # 鉴权失败 / 余额不足这类「重试也没用」的错误：直接上报，别静默吞掉
  class FatalTranslationError < TranslationError; end

  # 把日文歌词逐行翻成中文。
  # 支持任意 OpenAI 兼容接口（DeepSeek / OpenAI / 本地 Ollama / LM Studio …），
  # 另外带一个免 key 的 MyMemory 兜底（质量一般，够用）。
  class Translator
    LANG_NAMES = {
      'zh-CN' => '简体中文',
      'zh-TW' => '繁體中文',
      'zh' => '中文',
      'en' => 'English',
      'ko' => '한국어'
    }.freeze

    SYSTEM = <<~TXT
      你是专业的日语歌词翻译。把日文歌词逐行译成目标语言。
      要求：
      1. 保持口语感和情绪，可以意译，不要逐字硬译；
      2. 不要添加解释、注释或原文；
      3. 只保留译文本身，长度尽量接近原句，适合作为歌词一行显示；
      4. 重复的副歌也要逐行翻译，不要合并或省略。
    TXT

    CHUNK = 40
    BATCH = 12      # 每批多少行送一次模型
    WINDOW = 4      # 当前位置前后各几行先翻
    THREADS = 3     # 并发请求数

    def initialize(config, opts = {})
      @config = config
      @mode = (opts[:translator] || config.translator).to_s
      @lang = (opts[:lang] || config['target_lang']).to_s
      @model = opts[:model] || config['model']
      @base_url = (opts[:base_url] || config['base_url']).to_s.chomp('/')
      @api_key = opts[:key] || config.api_key
      @log = opts[:log]
    end

    attr_reader :mode, :model

    def name
      case @mode
      when 'none' then '不翻译'
      when 'mymemory' then 'MyMemory（免费）'
      else @model.to_s
      end
    end

    def available?
      return true if %w[none mymemory].include?(@mode)

      !@api_key.to_s.empty?
    end

    def unavailable_reason
      <<~TXT.strip
        没有可用的翻译 API Key（后端：#{@mode}）。
        任选一种：
          · am-lyrics config set api_key sk-xxxx        # 存到配置文件
          · export DEEPSEEK_API_KEY=sk-xxxx             # 或者放环境变量
          · 加 --translator mymemory                    # 或者用免费兜底（质量一般）
      TXT
    end

    def lang_name
      LANG_NAMES[@lang] || @lang
    end

    # 返回与 lines 等长的译文数组，空行的译文是 ""。
    #
    # start_index：当前播放到第几行。附近的行会被优先翻译，
    #              这样一开唱就能看到当前这句的中文，不用等整首翻完。
    # on_chunk：每译完一批就回调 (行号数组, 对应译文数组)，可以边翻边显示。
    def translate(lines, title: nil, artist: nil, on_progress: nil, cancel: nil,
                  start_index: 0, on_chunk: nil)
      texts = lines.map { |l| l.respond_to?(:text) ? l.text.to_s : l.to_s }
      return [] if texts.empty?

      case @mode
      when 'none' then Array.new(texts.size, '')
      when 'mymemory'
        by_paragraph(texts, on_progress, cancel, chunk_size, on_chunk) { |batch| mymemory_batch(batch) }
      else
        llm_progressive(texts, title, artist, start_index.to_i, on_progress, cancel, on_chunk)
      end
    end

    private

    def log(msg)
      @log&.call(msg)
    end

    # MyMemory 单次请求有 500 字节上限，所以小批走；LLM 可以一次 40 行。
    def chunk_size
      @mode == 'mymemory' ? 6 : CHUNK
    end

    # 统一的分批逻辑：跳过空行，每批交给 block，block 返回等长译文数组。
    def by_paragraph(texts, on_progress, cancel, size, on_chunk = nil)
      out = Array.new(texts.size, '')
      idxs = (0...texts.size).select { |i| !texts[i].strip.empty? }
      total = idxs.size
      done = 0

      idxs.each_slice(size) do |idxs_chunk|
        break if cancel&.call # 切歌了：已译好的部分照样返回

        batch = idxs_chunk.map { |i| texts[i] }
        result = yield(batch)
        result = [] unless result.is_a?(Array)

        idxs_chunk.each_with_index do |idx, j|
          out[idx] = result[j].to_s.strip
        end
        done += idxs_chunk.size
        on_chunk&.call(idxs_chunk, idxs_chunk.map { |i| out[i] })
        on_progress&.call(done, total)
      end
      out
    end

    # LLM 走这条路：小批 + 并发 + 就近优先。
    # 第一批只翻当前句前后几行，通常 1 秒多就能看到中文；剩下的同时并发补齐。
    def llm_progressive(texts, title, artist, start_index, on_progress, cancel, on_chunk)
      out = Array.new(texts.size, '')
      idxs = (0...texts.size).select { |i| !texts[i].strip.empty? }
      total = idxs.size
      return out if idxs.empty?

      near = idxs.select { |i| (i - start_index).abs <= WINDOW }
      rest = (idxs - near).sort_by { |i| (i - start_index).abs }

      batches = []
      batches << near unless near.empty?
      rest.each_slice(BATCH) { |slice| batches << slice }
      batches = batches.sort_by { |b| b.map { |i| (i - start_index).abs }.min }

      mutex = Mutex.new
      done = 0
      fatal = nil
      first_err = nil

      # 当前这一小段单独先跑：不和后面的请求抢带宽，通常 1 秒内就能显示中文
      if near.any?
        batches = batches.reject { |b| b.equal?(near) }
        begin
          values = with_http { |http| llm_batch(near.map { |i| texts[i] }, title, artist, http: http) }
          near.each_with_index { |idx, j| out[idx] = values[j].to_s.strip }
          done += near.size
          on_chunk&.call(near, near.map { |i| out[i] })
          on_progress&.call(done, total)
        rescue FatalTranslationError
          raise # Key 错了 / 没余额：后面的批次一样会失败，直接报给界面
        rescue StandardError => e
          first_err ||= e
          log "当前段落翻译失败（#{e.message}），交给后面的批次重试"
          batches.unshift(near)
        end
        return out if batches.empty?
      end

      queue = Queue.new
      batches.each { |b| queue << b }
      queue.close

      workers = Array.new([THREADS, batches.size].min) do
        Thread.new do
          with_http do |http|
            loop do
              # 切歌了就停：已经译好的部分照样返回，交给缓存层存下来
              break if fatal || cancel&.call

              batch = begin
                queue.pop(true)
              rescue ThreadError
                break
              end

              begin
                values = llm_batch(batch.map { |i| texts[i] }, title, artist, http: http)
              rescue FatalTranslationError => e
                mutex.synchronize { fatal ||= e }
                break
              rescue StandardError => e
                mutex.synchronize { first_err ||= e }
                log "这一批翻译失败（#{e.message}），跳过"
                next
              end

              mutex.synchronize do
                batch.each_with_index { |idx, j| out[idx] = values[j].to_s.strip }
                done += batch.size
                on_chunk&.call(batch, batch.map { |i| out[i] })
                on_progress&.call(done, total)
              end
            end
          end
        end
      end
      workers.each(&:join)
      raise fatal if fatal
      # 整首一行都没译出来且不是用户切歌取消：把真实错误抛出去，别让界面静默无中文
      raise first_err if done.zero? && first_err && !cancel&.call

      out
    end

    # ---------------- OpenAI 兼容 ---------------- #

    def llm_batch(chunk, title, artist, http: nil)
      numbered = chunk.each_with_index.map { |t, i| "#{i + 1}. #{t}" }.join("\n")
      user = <<~TXT
        歌名：#{title}
        歌手：#{artist}
        目标语言：#{lang_name}

        下面是 #{chunk.size} 行日文歌词，请逐行翻译。只输出 JSON：
        {"translations": ["第1行译文", "第2行译文", "..."]}

        必须严格输出 #{chunk.size} 个元素，顺序和行号一一对应。

        歌词：
        #{numbered}
      TXT

      content = chat(user, http: http)
      arr = strip_numbering(parse_array(content))
      return arr if arr.size == chunk.size

      log "整批译文行数不符（期望 #{chunk.size}，实际 #{arr.size}），改为逐行翻译"
      chunk.map do |single|
        # 逐行兜底不要求 JSON：否则模型会回 {"translation": "..."}，原样显示在歌词里
        resp = chat(<<~TXT, json: false, http: http)
          把下面这一句日文歌词译成#{lang_name}，只输出译文本身，不要引号和解释。
          歌名：#{title}　歌手：#{artist}
          原文：#{single}
        TXT
        clean_single(resp)
      end
    end

    # 模型偶尔会照抄输入里的行号：「1. 译文」
    def strip_numbering(arr)
      return arr unless arr.size > 1

      numbered = arr.each_with_index.all? { |s, i| s.to_s.start_with?("#{i + 1}.", "#{i + 1}、") }
      return arr unless numbered

      arr.each_with_index.map { |s, i| s.to_s.sub(/\A#{i + 1}[.、]\s*/, '') }
    end

    def clean_single(resp)
      s = resp.to_s.strip
      if s.start_with?('{', '[', '```')
        parsed = parse_array(s)
        if parsed.empty? && (h = extract_json(s)).is_a?(Hash)
          parsed = [h['translation'] || h['zh'] || h['text'] || h.values.first].compact.map(&:to_s)
        end
        s = parsed.first.to_s.strip unless parsed.empty?
      end
      s.gsub(/\A["'“”「]|["'“”」]\z/, '')
    end

    def chat(user, json: true, http: nil)
      uri = chat_uri
      base = {
        'model' => @model,
        'temperature' => 0.3,
        'stream' => false,
        'messages' => [
          { 'role' => 'system', 'content' => SYSTEM },
          { 'role' => 'user', 'content' => user }
        ]
      }

      if json
        code, body = post_json(uri, base.merge('response_format' => { 'type' => 'json_object' }), http: http)
        # 有些兼容实现不认 response_format，400/422 时退一步重发
        code, body = post_json(uri, base, http: http) if [400, 422].include?(code)
      else
        code, body = post_json(uri, base, http: http)
      end

      case code
      when 200
        data = safe_json(body)
        raise TranslationError, "翻译接口返回了无法解析的内容：#{body.to_s[0, 120]}" unless data.is_a?(Hash)

        data.dig('choices', 0, 'message', 'content').to_s
      when 401, 403
        raise FatalTranslationError, "翻译接口鉴权失败（HTTP #{code}），请检查 api_key。"
      when 402
        raise FatalTranslationError, '翻译接口余额不足（HTTP 402）。'
      when 429
        raise TranslationError, '翻译接口限流（HTTP 429），稍后再试。'
      else
        detail = body.to_s[0, 300]
        raise TranslationError, "翻译接口返回 HTTP #{code}：#{detail}"
      end
    end

    def chat_uri
      URI("#{@base_url}/chat/completions")
    end

    # 同一线程复用一条 Keep-Alive TLS 连接，省掉每个批次重复握手
    def with_http
      uri = chat_uri
      http = build_http(uri)
      http.start
      yield http
    rescue StandardError
      yield nil
    ensure
      begin
        http&.finish if http&.started?
      rescue StandardError
        nil
      end
    end

    def build_http(uri)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == 'https'
      http.open_timeout = 10
      http.read_timeout = 120
      http.keep_alive_timeout = 30 if http.respond_to?(:keep_alive_timeout=)
      http
    end

    def post_json(uri, payload, retries: 3, http: nil)
      attempt = 0
      body_json = JSON.generate(payload)
      begin
        attempt += 1
        req = Net::HTTP::Post.new(uri.request_uri.empty? ? '/' : uri.request_uri)
        req['Content-Type'] = 'application/json'
        req['Authorization'] = "Bearer #{@api_key}"
        req.body = body_json
        client = (attempt == 1 && http&.started?) ? http : build_http(uri)
        res = client.request(req)
        [res.code.to_i, res.body]
      rescue StandardError => e
        raise TranslationError, "网络错误：#{e.message}" if attempt >= retries

        sleep(1.2 * attempt)
        retry
      end
    end

    # ---------------- 免费兜底 ---------------- #

    def mymemory_batch(batch)
      joined = batch.join("\n")
      translated = mymemory_query(joined)
      parts = translated.to_s.split(/\r?\n/).map(&:strip)
      return parts.first(batch.size) if parts.size == batch.size && !parts.empty?

      # 行数对不上就退回逐行（慢但稳）
      batch.map do |text|
        sleep 0.25
        mymemory_query(text)
      end
    end

    def mymemory_query(text)
      uri = URI('https://api.mymemory.translated.net/get')
      uri.query = URI.encode_www_form('q' => text, 'langpair' => "ja|#{@lang}")
      res = Net::HTTP.get_response(uri)
      if res.code.to_i == 429
        sleep 2
        res = Net::HTTP.get_response(uri)
      end
      data = safe_json(res.body)
      raw = data.dig('responseData', 'translatedText').to_s
      CGI.unescapeHTML(raw).strip
    rescue StandardError => e
      log "MyMemory 请求失败：#{e.message}"
      ''
    end

    def parse_array(content)
      data = extract_json(content)
      arr = case data
            when Array then data
            when Hash then data['translations'] || data['lines'] || data['result']
            end
      return [] unless arr.is_a?(Array)

      arr.map { |x| x.is_a?(Hash) ? (x['zh'] || x['translation'] || x['text']).to_s : x.to_s }
    end

    def extract_json(str)
      s = str.to_s.strip
      s = s.sub(/\A```(?:json)?\s*/i, '').sub(/```\s*\z/, '').strip
      safe_json(s) || begin
        m = s.match(/(\{.*\}|\[.*\])/m)
        m ? safe_json(m[1]) : nil
      end
    end

    def safe_json(str)
      JSON.parse(str.to_s)
    rescue JSON::ParserError
      nil
    end
  end
end
