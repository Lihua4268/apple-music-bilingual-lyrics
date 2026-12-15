# frozen_string_literal: true

require 'json'
require 'fileutils'

module AmLyrics
  # 配置解析顺序：内置默认值 < ~/.am-lyrics/config.json < 环境变量
  class Config
    DEFAULTS = {
      'translator'  => 'deepseek',
      'base_url'    => 'https://api.deepseek.com',
      'model'       => 'deepseek-chat',
      'api_key'     => nil,
      'target_lang' => 'zh-CN',
      'poll'        => 1.0,
      'port'        => 8777,
      'lrc_dir'     => File.join(Dir.home, 'Music', 'Lyrics'),
      'lrc_style'   => 'inline',
      'context_before' => 3,
      'context_after'  => 3,
      'artwork'        => true
    }.freeze

    ENV_MAP = {
      'AM_LYRICS_TRANSLATOR' => 'translator',
      'AM_LYRICS_BASE_URL'   => 'base_url',
      'AM_LYRICS_MODEL'      => 'model',
      'AM_LYRICS_LANG'       => 'target_lang',
      'AM_LYRICS_POLL'       => 'poll',
      'AM_LYRICS_PORT'       => 'port',
      'AM_LYRICS_LRC_DIR'    => 'lrc_dir'
    }.freeze

    # 每个翻译后端可以从哪些环境变量里找 key
    API_KEY_ENV = {
      'deepseek' => %w[DEEPSEEK_API_KEY],
      'openai'   => %w[OPENAI_API_KEY],
      'llm'      => %w[OPENAI_API_KEY DEEPSEEK_API_KEY],
      'mymemory' => [],
      'none'     => []
    }.freeze

    NUMERIC_KEYS = %w[poll port context_before context_after].freeze
    BOOLEAN_KEYS = %w[artwork].freeze

    # "false" / "0" / "no" / "off" → false，其余为 true（配置文件里可能存成了字符串）
    def self.truthy?(value)
      return value unless value.is_a?(String)

      !%w[false 0 no off].include?(value.strip.downcase)
    end

    class << self
      def home
        h = ENV['AM_LYRICS_HOME']
        h.nil? || h.empty? ? File.join(Dir.home, '.am-lyrics') : File.expand_path(h)
      end

      def cache_dir
        File.join(home, 'cache')
      end
    end

    attr_reader :path

    def initialize(path = nil)
      @path = path || File.join(self.class.home, 'config.json')
      @data = DEFAULTS.dup
      load_file
      load_env
    end

    def [](key)
      @data[key.to_s]
    end

    def fetch(key, default = nil)
      @data.fetch(key.to_s, default)
    end

    def []=(key, value)
      @data[key.to_s] = value
    end

    def to_h
      @data.dup
    end

    def api_key
      stored = @data['api_key']
      return stored unless stored.nil? || stored.to_s.empty?

      (API_KEY_ENV[@data['translator'].to_s] || []).each do |env|
        v = ENV[env]
        return v unless v.nil? || v.empty?
      end
      nil
    end

    def translator
      @data['translator'].to_s
    end

    def poll
      v = @data['poll'].to_f
      v < 0.2 ? 0.2 : v
    end

    def port
      @data['port'].to_i
    end

    def save
      FileUtils.mkdir_p(File.dirname(@path))
      File.open(@path, 'w', 0o600) do |f|
        f.write(JSON.pretty_generate(@data))
      end
      File.chmod(0o600, @path)
      @path
    end

    def set(key, value)
      key = key.to_s
      raise ArgumentError, "未知配置项：#{key}" unless DEFAULTS.key?(key)

      @data[key] = coerce(key, value)
      save
      @data[key]
    end

    def unset(key)
      key = key.to_s
      @data[key] = DEFAULTS[key]
      save
    end

    private

    def coerce(key, value)
      return value unless value.is_a?(String)
      return value.to_f if key == 'poll'
      return value.to_i if %w[port context_before context_after].include?(key)
      return self.class.truthy?(value) if BOOLEAN_KEYS.include?(key)

      value
    end

    def load_file
      return unless File.exist?(@path)

      parsed = JSON.parse(File.read(@path))
      return unless parsed.is_a?(Hash)

      parsed.each { |k, v| @data[k] = coerce(k, v) if DEFAULTS.key?(k) }
    rescue JSON::ParserError
      warn "配置文件 #{@path} 不是合法 JSON，已忽略。"
    end

    def load_env
      ENV_MAP.each do |env, key|
        v = ENV[env]
        next if v.nil? || v.empty?

        @data[key] = coerce(key, v)
      end
    end
  end
end
