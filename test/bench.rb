# frozen_string_literal: true

$LOAD_PATH.unshift(File.expand_path('../lib', __dir__))
require 'am_lyrics'

name = ARGV[0] || '夜に駆ける'
artist = ARGV[1] || 'YOASOBI'
start = (ARGV[2] || '0').to_i

config = AmLyrics::Config.new
lib = AmLyrics::Library.new(config)
track = AmLyrics::Track.new(state: 'playing', name: name, artist: artist, album: '',
                            duration: 259, position: 0, at: 0)

t0 = Time.now
song = lib.build(track, translate: false)
puts "歌词就绪：#{song.lines.size} 行，#{(Time.now - t0).round(2)}s  (来源 #{song.source})"

first = nil
total = song.lines.count { |l| !l.text.to_s.strip.empty? }
lib.translations_for(track, song.lines, start_index: start, on_chunk: lambda { |idx, _vals|
  first ||= Time.now - t0
  puts "  第 #{idx.first}~#{idx.last} 行译完 @ #{(Time.now - t0).round(2)}s"
}) { |done, _all| puts "  进度 #{done}/#{total}" if done == total }

puts "首句译文：#{first ? "#{first.round(2)}s" : '无'}"
puts "整首完成：#{(Time.now - t0).round(2)}s"
song.translations = lib.translations_for(track, song.lines, start_index: start)
(0...song.lines.size).each do |i|
  next if song.lines[i].text.to_s.strip.empty?

  puts "  [#{AmLyrics::Lrc.timestamp(song.lines[i].time)}] #{song.lines[i].text}  →  #{song.translation_at(i)}"
end
