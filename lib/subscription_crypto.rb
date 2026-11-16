# frozen_string_literal: true

require 'openssl'
require 'securerandom'
require 'base64'
require 'json'

# Authenticated envelope encryption, not end-to-end encryption. Credentials are
# random 256-bit bearer secrets, not user passwords; HKDF separates their uses.
# No plaintext key or server-wide master password is written to disk.
module SubscriptionCrypto
  class Error < StandardError; end

  module_function

  def key
    SecureRandom.random_bytes(32)
  end

  def credential_key(credential, context)
    raise Error, 'invalid credential' unless credential.is_a?(String) && credential.match?(/\A[0-9a-f]{64}\z/)

    OpenSSL::KDF.hkdf([credential].pack('H*'), salt: 'mihomo-subscriptions-v2', info: context,
                      length: 32, hash: 'SHA256')
  end

  def seal(key, plaintext, context)
    cipher = OpenSSL::Cipher.new('aes-256-gcm').encrypt
    cipher.key = key
    nonce = SecureRandom.random_bytes(12)
    cipher.iv = nonce
    cipher.auth_data = context
    ciphertext = plaintext.empty? ? ''.b : cipher.update(plaintext)
    ciphertext << cipher.final
    JSON.generate([2, Base64.strict_encode64(nonce), Base64.strict_encode64(ciphertext),
                   Base64.strict_encode64(cipher.auth_tag(16))])
  end

  def open(key, envelope, context)
    parts = JSON.parse(envelope)
    unless parts.is_a?(Array) && parts.size == 4 && parts[0] == 2 && parts.drop(1).all? { |part| part.is_a?(String) }
      raise Error, 'invalid envelope'
    end
    nonce, ciphertext, tag = parts.drop(1).map { |part| Base64.strict_decode64(part) }
    raise Error, 'invalid envelope' unless nonce.bytesize == 12 && tag.bytesize == 16

    cipher = OpenSSL::Cipher.new('aes-256-gcm').decrypt
    cipher.key = key
    cipher.iv = nonce
    cipher.auth_tag = tag
    cipher.auth_data = context
    plaintext = ciphertext.empty? ? ''.b : cipher.update(ciphertext)
    plaintext << cipher.final
  rescue JSON::ParserError, ArgumentError, TypeError, OpenSSL::Cipher::CipherError
    raise Error, 'encrypted data could not be authenticated'
  end

  def text(key, envelope, context)
    plaintext = open(key, envelope, context).force_encoding(Encoding::UTF_8)
    raise Error, 'invalid encrypted text' unless plaintext.valid_encoding?

    plaintext
  end

  def wrap(credential, key, context)
    seal(credential_key(credential, context), key, context)
  end

  def unwrap(credential, envelope, context)
    value = open(credential_key(credential, context), envelope, context)
    raise Error, 'invalid encrypted key' unless value.bytesize == 32

    value
  end

  def encode_key(key)
    Base64.strict_encode64(key)
  end

  def decode_key(encoded)
    raise Error, 'invalid encrypted key' unless encoded.is_a?(String)

    value = Base64.strict_decode64(encoded)
    raise Error, 'invalid encrypted key' unless value.bytesize == 32

    value
  rescue ArgumentError, TypeError
    raise Error, 'invalid encrypted key'
  end
end
