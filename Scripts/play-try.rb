# TRY, never commit: does Play take the closed test's tester group on the internal track too?
require 'digest'
ENV['PLAY_TRACKS'] = ''; ENV.delete('GITHUB_OUTPUT')
require_relative 'play-review-state'
pkg = ENV.fetch('PLAY_PACKAGE'); tok = token(JSON.parse(ENV.fetch('PLAY_SA_JSON')))
edit = api('post', "#{pkg}/edits", tok)['id']
def call(m, path, tok, body = nil)
  uri = URI("https://androidpublisher.googleapis.com/androidpublisher/v3/applications/#{path}")
  req = Net::HTTP.const_get(m).new(uri); req['Authorization'] = "Bearer #{tok}"; req['Content-Type'] = 'application/json'
  req.body = body ? JSON.generate(body) : ''
  r = Net::HTTP.start(uri.host, uri.port, use_ssl: true) { |h| h.request(req) }
  [r.code, r.body.to_s]
end
begin
  groups = api('get', "#{pkg}/edits/#{edit}/testers/alpha", tok)['googleGroups']
  hide = ->(s) { groups.each { |g| s = s.gsub(g, '<group>') }; s }
  g = groups.first
  puts "group ends with: #{g.split('@').last}; name length #{g.split('@').first.size}"
  code, body = call('Put', "#{pkg}/edits/#{edit}/testers/internal", tok, { googleGroups: groups })
  puts "set internal: #{code} #{hide.(body)[0, 400]}"
  code, body = call('Get', "#{pkg}/edits/#{edit}/testers/internal", tok)
  puts "now internal: #{code} #{hide.(body)[0, 200]}"
  code, body = call('Post', "#{pkg}/edits/#{edit}:validate", tok)
  puts "validate: #{code} #{hide.(body)[0, 400]}"
ensure
  api('delete', "#{pkg}/edits/#{edit}", tok) rescue nil
end
