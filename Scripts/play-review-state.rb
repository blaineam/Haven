#!/usr/bin/env ruby
# frozen_string_literal: true
# READ-ONLY look at the Google Play production track, so a run can say out loud that a new
# commit will restart a review that is already in flight.
#
# Why: Play cancels an in-review submission whenever a newer edit is committed, and the review
# clock starts over. Every extra commit is therefore a delay, not a no-op.
#
# What it does: edits.insert (opens an UNCOMMITTED edit) -> edits.tracks.get -> edits.delete.
# It never calls edits.commit, so it creates no submission. Standard library only (RS256 JWT
# for the service account), so it needs no gem on the runner.
#
# Limit, stated plainly: the Publishing API does not expose "in review". A release that Google
# is still reviewing reads as `completed` once committed, exactly like a published one. What the
# API does show is a staged rollout (`inProgress`), a `halted` release and an uncommitted
# `draft`. So `pending` is "the API can see something unfinished"; a freshly committed full
# release is caught by the run-history check in the workflow (recent_release), not here.
#
#   env: PLAY_SA_JSON (service account JSON), PLAY_PACKAGE, PLAY_TRACKS (default "production"),
#        GITHUB_OUTPUT (optional)
#   stdout: ::warning:: lines + a summary. Exit 0 always: a lookup failure must not block a release.
#   `--classify` reads a track JSON on stdin and prints the verdict (used by the tests).
require 'json'
require 'net/http'
require 'openssl'
require 'base64'
require 'uri'

PENDING = %w[inProgress halted draft].freeze

def classify(track)
  rels = Array(track['releases'])
  rels.select { |r| PENDING.include?(r['status']) }.map do |r|
    { 'status' => r['status'], 'versionCodes' => Array(r['versionCodes']), 'userFraction' => r['userFraction'] }
  end
end

if ARGV.first == '--classify'
  puts JSON.generate(classify(JSON.parse($stdin.read)))
  exit 0
end

def b64(s)
  Base64.urlsafe_encode64(s, padding: false)
end

def token(sa)
  now = Time.now.to_i
  head = b64('{"alg":"RS256","typ":"JWT"}')
  claims = b64(JSON.generate(iss: sa['client_email'], scope: 'https://www.googleapis.com/auth/androidpublisher',
                             aud: 'https://oauth2.googleapis.com/token', iat: now, exp: now + 600))
  sig = OpenSSL::PKey::RSA.new(sa['private_key']).sign('SHA256', "#{head}.#{claims}")
  res = Net::HTTP.post_form(URI('https://oauth2.googleapis.com/token'),
                            'grant_type' => 'urn:ietf:params:oauth:grant-type:jwt-bearer',
                            'assertion' => "#{head}.#{claims}.#{b64(sig)}")
  JSON.parse(res.body).fetch('access_token')
end

def api(method, path, tok)
  uri = URI("https://androidpublisher.googleapis.com/androidpublisher/v3/applications/#{path}")
  req = Net::HTTP.const_get(method.capitalize).new(uri)
  req['Authorization'] = "Bearer #{tok}"
  req['Content-Length'] = '0' if method == 'post'
  res = Net::HTTP.start(uri.host, uri.port, use_ssl: true) { |h| h.request(req) }
  raise "#{method} #{path} -> #{res.code}" unless res.code.start_with?('2')
  res.body.to_s.empty? ? {} : JSON.parse(res.body)
end

pending = false
summary = []
begin
  sa = JSON.parse(ENV.fetch('PLAY_SA_JSON'))
  pkg = ENV.fetch('PLAY_PACKAGE')
  tok = token(sa)
  edit = api('post', "#{pkg}/edits", tok)['id']
  begin
    ENV.fetch('PLAY_TRACKS', 'production').split.each do |t|
      hits = classify(api('get', "#{pkg}/edits/#{edit}/tracks/#{t}", tok))
      next if hits.empty?
      pending = true
      hits.each do |h|
        line = "#{t}: release #{h['versionCodes'].join(',')} is #{h['status']}#{h['userFraction'] ? " (#{h['userFraction']})" : ''}"
        summary << line
        puts "::warning title=Play release already in flight::#{line}. Committing another Play edit now restarts Google's review. " \
             'One commit per release; do not push or dispatch again until this one is through.'
      end
    end
  ensure
    api('delete', "#{pkg}/edits/#{edit}", tok) rescue nil
  end
rescue StandardError => e
  puts "::notice::Play review-state lookup skipped (#{e.class}: #{e.message[0, 120]})"
end
puts(pending ? "Play review state: #{summary.join('; ')}" : 'Play review state: nothing unfinished visible on the checked tracks')
if (out = ENV['GITHUB_OUTPUT'])
  File.open(out, 'a') { |f| f.puts "pending=#{pending}"; f.puts "summary=#{summary.join('; ')}" }
end
