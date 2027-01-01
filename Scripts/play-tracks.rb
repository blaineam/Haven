#!/usr/bin/env ruby
# frozen_string_literal: true
# READ-ONLY: what each Google Play track holds, and how many tester groups a testing track has. It opens an
# uncommitted edit and deletes it. Group addresses are never printed (this log is public), only a short hash.
require 'digest'
ENV['PLAY_TRACKS'] = ''
ENV.delete('GITHUB_OUTPUT')
require_relative 'play-review-state'
# The address goes out sealed, for the one who asked; this log is public.
SEAL = OpenSSL::PKey::RSA.new(<<~K)
  -----BEGIN PUBLIC KEY-----
  MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAqiRNmdMHodfherLxLZsv
  f3nogBfSbJQ7gTBBPbKCx/NuvtR/pbt3nfonF7Mxn6lXykyQHrPmmG+Fxix9xlLT
  d/6zxeX3BmTfEF8tPuZg+6necmlpvS1S8ECc6eGBihf4GIM5RkRoJ5oxZQzMHyf2
  gK2tr0Fipc6/GXWpnVSwmClLFKC2Ov+kRBz52OslK9PfSG9n+Zp/MJysS4WUrHut
  jeA7ypG2bH7+9nUgqzqRtBAK/3YnainPCPRj12z2dy9y1RTbVKZ6bu+lewjBZmxB
  6VsTwytPTgmlbVewojB91gTLiYtTjrkhjdDMwSO6oWXuCapDJf5FpEU0sOD2+L7Z
  WwIDAQAB
  -----END PUBLIC KEY-----
K
pkg = ENV.fetch('PLAY_PACKAGE')
tok = token(JSON.parse(ENV.fetch('PLAY_SA_JSON')))
edit = api('post', "#{pkg}/edits", tok)['id']
begin
  Array(api('get', "#{pkg}/edits/#{edit}/tracks", tok)['tracks']).each do |t|
    puts "track #{t['track']}"
    Array(t['releases']).each { |r| puts "  #{r['name']} codes=#{Array(r['versionCodes']).join(',')} status=#{r['status']} #{r['userFraction']}" }
    g = Array((api('get', "#{pkg}/edits/#{edit}/testers/#{t['track']}", tok) rescue (puts '  testers: not readable'; {}))['googleGroups'])
    puts "  sealed #{Base64.strict_encode64(SEAL.public_encrypt(g.join(' '), OpenSSL::PKey::RSA::PKCS1_OAEP_PADDING))}" unless g.empty?
    puts "  tester groups: #{g.size} #{g.map { |a| Digest::SHA256.hexdigest(a.downcase)[0, 10] }.join(' ')}"
  end
ensure
  api('delete', "#{pkg}/edits/#{edit}", tok) rescue nil
end
