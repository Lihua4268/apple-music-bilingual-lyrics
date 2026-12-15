# frozen_string_literal: true

module AmLyrics
  # 标准 LRC 的解析与生成。
  module Lrc
    Line = Struct.new(:time, :text)

    TIMESTAMP = /\[(\d{1,3}):(\d{1,2}(?:[.:]\d{1,3})?)\]/.freeze
    OFFSET = /\A\s*\[offset:\s*(-?\d+)\s*\]\s*\z/i.freeze
    META = /\A\s*\[(ti|ar|al|by|re|ve|length|offset):.*\]\s*\z/i.freeze

    class << self
      # 返回按时间排序的 Line 数组，已经应用 [offset:] 标签。
      def parse(text)
        offset = 0.0
        lines = []

        text.to_s.each_line do |raw|
          raw = raw.chomp
          next if raw.strip.empty?

          if (m = raw.match(OFFSET))
            offset = m[1].to_f / 1000.0
            next
          end
          next if raw.match?(META)

          rest = raw
          stamps = []
          while (m = rest.match(/\A\s*#{TIMESTAMP}/))
            stamps << (m[1].to_i * 60 + m[2].tr(':', '.').to_f)
            rest = m.post_match
          end
          next if stamps.empty?

          body = rest.strip.gsub(/\s+/, ' ')
          stamps.each { |t| lines << Line.new((t + offset).round(3), body) }
        end

        lines.sort_by!(&:time)
        dedupe(lines)
      end

      # 歌词文件里常见的整行重复（同一句挂两个时间戳）在这里合并。
      def dedupe(lines)
        out = []
        lines.each do |l|
          if out.last && out.last.time == l.time
            out.last.text = l.text if out.last.text.empty?
            next
          end
          out << l
        end
        out
      end

      def timestamp(seconds)
        cs = [seconds.to_f, 0.0].max
        cs = (cs * 100).round
        format('[%02d:%02d.%02d]', cs / 6000, (cs % 6000) / 100, cs % 100)
      end

      # 生成 LRC 文本。
      # style:
      #   inline —— 原文和译文写在同一行：`[00:12.34]夜に駆ける ｜ 奔走在夜色里`
      #   stack  —— 两个时间戳相同的连续行，部分播放器只认第一行
      def render(lines, translations: nil, style: 'inline', meta: {})
        out = []
        meta.each do |k, v|
          next if v.to_s.strip.empty?

          out << "[#{k}:#{v}]"
        end

        lines.each_with_index do |line, i|
          ja = line.text.to_s
          zh = translations ? translations[i].to_s : ''
          case style
          when 'stack'
            out << "#{timestamp(line.time)}#{ja}"
            out << "#{timestamp(line.time)}#{zh}" unless zh.strip.empty?
          else
            body = zh.strip.empty? ? ja : "#{ja}  ｜  #{zh}"
            out << "#{timestamp(line.time)}#{body}"
          end
        end
        out.join("\n") + "\n"
      end

      def match_index(lines, position)
        return -1 if lines.nil? || lines.empty?

        idx = -1
        lines.each_with_index do |line, i|
          break if line.time > position

          idx = i
        end
        idx
      end
    end
  end
end
