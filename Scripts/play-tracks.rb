#!/usr/bin/env ruby
# frozen_string_literal: true
# READ-ONLY: what each Google Play track holds, and how many tester groups a testing track has. It opens an
# uncommitted edit and deletes it. Group addresses are never printed (this log is public), only a short hash.
require 'digest'
ENV['PLAY_TRACKS'] = ''
ENV.delete('GITHUB_OUTPUT')
require_relative 'play-review-state'
pkg = ENV.fetch('PLAY_PACKAGE')
tok = token(JSON.parse(ENV.fetch('PLAY_SA_JSON')))
edit = api('post', "#{pkg}/edits", tok)['id']
begin
  Array(api('get', "#{pkg}/edits/#{edit}/tracks", tok)['tracks']).each do |t|
    puts "track #{t['track']}"
    Array(t['releases']).each { |r| puts "  #{r['name']} codes=#{Array(r['versionCodes']).join(',')} status=#{r['status']} #{r['userFraction']}" }
    g = Array((api('get', "#{pkg}/edits/#{edit}/testers/#{t['track']}", tok) rescue (puts '  testers: not readable'; {}))['googleGroups'])
    puts "  tester groups: #{g.size} #{g.map { |a| Digest::SHA256.hexdigest(a.downcase)[0, 10] }.join(' ')}"
  end
ensure
  api('delete', "#{pkg}/edits/#{edit}", tok) rescue nil
end
