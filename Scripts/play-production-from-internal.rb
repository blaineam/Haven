#!/usr/bin/env ruby
# frozen_string_literal: true
# Puts the release that internal testing already has into production, in ONE commit: same package, same notes.
# Nothing is uploaded and the internal track keeps its release. The commit goes only when Play calls the edit valid.
#   env: PLAY_SA_JSON, PLAY_PACKAGE, VERSION_CODE, VERSION_NAME
ENV['PLAY_TRACKS'] = ''
OUT = ENV.delete('GITHUB_OUTPUT')
require_relative 'play-review-state'
pkg = ENV.fetch('PLAY_PACKAGE'); code = ENV.fetch('VERSION_CODE'); name = ENV.fetch('VERSION_NAME')
TOK = token(JSON.parse(ENV.fetch('PLAY_SA_JSON')))
def send_to(kind, path, body = nil)
  uri = URI("https://androidpublisher.googleapis.com/androidpublisher/v3/applications/#{path}")
  req = Net::HTTP.const_get(kind).new(uri)
  req['Authorization'] = "Bearer #{TOK}"; req['Content-Type'] = 'application/json'
  req.body = body ? JSON.generate(body) : ''
  res = Net::HTTP.start(uri.host, uri.port, use_ssl: true) { |h| h.request(req) }
  return JSON.parse(res.body) if res.code.start_with?('2')
  abort "::error::Play answered #{res.code} to #{path.split('/').last}: #{(JSON.parse(res.body)['error']['message'] rescue res.body)}"
end
edit = api('post', "#{pkg}/edits", TOK)['id']
done = false
begin
  have = Array(api('get', "#{pkg}/edits/#{edit}/tracks/internal", TOK)['releases']).find { |r| Array(r['versionCodes']).include?(code) }
  abort "::error::internal testing does not have #{code}" unless have && have['status'] == 'completed'
  live = Array(api('get', "#{pkg}/edits/#{edit}/tracks/production", TOK)['releases'])
  puts "production now: #{live.map { |r| "#{r['name']} #{r['versionCodes']} #{r['status']}" }.join('; ')}"
  abort '::error::production already has this or a newer one' if live.flat_map { |r| Array(r['versionCodes']) }.any? { |v| v.to_i >= code.to_i }
  send_to('Put', "#{pkg}/edits/#{edit}/tracks/production",
          { track: 'production', releases: [{ name: name, versionCodes: [code], status: 'completed', releaseNotes: have['releaseNotes'] }] })
  send_to('Post', "#{pkg}/edits/#{edit}:validate")
  send_to('Post', "#{pkg}/edits/#{edit}:commit")
  done = true
  puts "production: #{name} (#{code}) sent for review, notes in #{Array(have['releaseNotes']).size} languages"
ensure
  api('delete', "#{pkg}/edits/#{edit}", TOK) rescue nil unless done
end
