#!/usr/bin/env ruby
# frozen_string_literal: true
# Gives the closed test the release internal testing already has, and lets one more tester group in. ONE commit, only
# when Play calls it valid. Groups that are there stay. Production is not touched.
#   env: PLAY_SA_JSON, PLAY_PACKAGE, VERSION_CODE, VERSION_NAME, TESTER_GROUP
ENV['PLAY_TRACKS'] = ''
ENV.delete('GITHUB_OUTPUT')
require_relative 'play-review-state'
pkg = ENV.fetch('PLAY_PACKAGE'); code = ENV.fetch('VERSION_CODE'); group = ENV.fetch('TESTER_GROUP')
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
  abort "::error::internal testing does not have #{code}" unless have
  before = Array(api('get', "#{pkg}/edits/#{edit}/testers/alpha", TOK)['googleGroups'])
  send_to('Put', "#{pkg}/edits/#{edit}/testers/alpha", { googleGroups: before | [group] })
  send_to('Put', "#{pkg}/edits/#{edit}/tracks/alpha",
          { track: 'alpha', releases: [{ name: ENV.fetch('VERSION_NAME'), versionCodes: [code], status: 'completed', releaseNotes: have['releaseNotes'] }] })
  send_to('Post', "#{pkg}/edits/#{edit}:validate")
  send_to('Post', "#{pkg}/edits/#{edit}:commit")
  done = true
  puts "closed test: #{code} sent, tester groups #{before.size} -> #{(before | [group]).size}"
ensure
  api('delete', "#{pkg}/edits/#{edit}", TOK) rescue nil unless done
end
