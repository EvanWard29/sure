# frozen_string_literal: true

# Starling Bank Public API client, authenticated with a personal access token.
#
# Personal access tokens are limited to 5 requests per second and 1,000 per day, so
# requests are spaced out per client instance and a 429 is only retried when the wait
# is short: a long wait means the daily cap, which fails visibly and lets the next
# sync resume.
class Provider::Starling
  include HTTParty
  include SameOriginRedirects

  BASE_URL = "https://api.starlingbank.com/api/v2"
  BASE_URI = URI.parse(BASE_URL).freeze

  headers "User-Agent" => "Sure Finance Starling Client"
  default_options.merge!(verify: true, ssl_verify_mode: OpenSSL::SSL::VERIFY_PEER, timeout: 60)

  # Keeps clear of the 5 requests per second limit.
  MIN_REQUEST_INTERVAL = 0.25
  # A 429 asking for longer than this is treated as the daily cap.
  MAX_RATE_LIMIT_WAIT = 60
  MAX_RATE_LIMIT_RETRIES = 3
  DEFAULT_RATE_LIMIT_WAIT = 5
  # Stops a paging loop whose pages never run out.
  MAX_FEED_PAGES = 500

  class Error < StandardError
    attr_reader :error_type

    def initialize(message, error_type = :unknown)
      super(message)
      @error_type = error_type
    end
  end

  class ConfigurationError < Error; end
  class AuthenticationError < Error; end
  class RateLimitError < Error; end

  attr_reader :api_key, :request_count

  def initialize(api_key:)
    @api_key = api_key.to_s.strip
    @last_request_at = nil
    @request_count = 0
    validate_configuration!
  end

  # GET /identity/token: who the token belongs to and what it may read.
  def token_identity
    get("/identity/token")
  end

  # Every account the token can see, as Starling reports them.
  def list_accounts
    Array(get("/accounts")[:accounts])
  end

  # GET /accounts/{uid}/balance
  def get_balance(account_uid:)
    get("/accounts/#{encode(account_uid)}/balance")
  end

  # An account's Spaces: { savingsGoals: [...], spendingSpaces: [...] }. Starling's app calls
  # both "Spaces"; the API reports one without its own card or bills as a savings goal.
  def get_spaces(account_uid:)
    get("/account/#{encode(account_uid)}/spaces")
  end

  # Every feed item of one category (an account's default category, or a Space) whose
  # transaction time falls in the window, across all pages.
  def feed_items(account_uid:, category_uid:, since:, until_time: Time.current)
    path = "/feed/account/#{encode(account_uid)}/category/#{encode(category_uid)}/paginated-transactions"
    query = {
      minTransactionTimestamp: iso8601(since),
      maxTransactionTimestamp: iso8601(until_time)
    }

    items = []
    seen_items = Set.new
    seen_pages = Set.new
    next_path = path
    next_query = query
    pages = 0

    while next_path
      page_key = [ next_path, next_query ]
      raise Error.new("Starling pagination loop detected", :pagination_loop) unless seen_pages.add?(page_key)

      pages += 1
      raise Error.new("Starling feed exceeded #{MAX_FEED_PAGES} pages", :pagination_limit) if pages > MAX_FEED_PAGES

      response = get(next_path, query: next_query)
      Array(response[:feedItems]).each do |item|
        items << item if seen_items.add?(item[:feedItemUid])
      end

      next_path, next_query = next_page(response.dig(:links, :next), path)
    end

    items
  end

  private

    RETRYABLE_ERRORS = [
      SocketError, Net::OpenTimeout, Net::ReadTimeout,
      Errno::ECONNRESET, Errno::ECONNREFUSED, Errno::ETIMEDOUT, EOFError
    ].freeze

    MAX_RETRIES = 3
    INITIAL_RETRY_DELAY = 2 # seconds

    def validate_configuration!
      raise ConfigurationError, "Api key is required" if @api_key.blank?
    end

    def get(path, query: nil)
      rate_limit_retries = 0

      loop do
        response = with_retries(path) do
          throttle
          self.class.get("#{BASE_URL}#{path}", headers: auth_headers, query: query)
        end

        return handle_response(response) unless response.code == 429

        wait = retry_after(response)
        if wait > MAX_RATE_LIMIT_WAIT || rate_limit_retries >= MAX_RATE_LIMIT_RETRIES
          raise RateLimitError.new(
            "Starling rate limit reached (retry after #{wait}s). Imported data is kept; the next sync resumes.",
            :rate_limited
          )
        end

        rate_limit_retries += 1
        Rails.logger.warn "Starling API: rate limited, waiting #{wait}s (attempt #{rate_limit_retries}/#{MAX_RATE_LIMIT_RETRIES})"
        sleep(wait)
      end
    end

    # Spaces requests at least MIN_REQUEST_INTERVAL apart for this token.
    def throttle
      if @last_request_at
        elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - @last_request_at
        sleep(MIN_REQUEST_INTERVAL - elapsed) if elapsed < MIN_REQUEST_INTERVAL
      end
      @last_request_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @request_count += 1
    end

    def retry_after(response)
      header = response.headers["retry-after"].to_s.strip
      header.match?(/\A\d+(\.\d+)?\z/) ? header.to_f.ceil : DEFAULT_RATE_LIMIT_WAIT
    end

    # `links.next` may be an absolute URL, an absolute path or a bare query string.
    # Only the token's own API host is followed.
    def next_page(link, current_path)
      return nil if link.blank?

      uri = URI.parse(link.to_s)
      if uri.host
        unless uri.host == BASE_URI.host
          raise Error.new("Starling returned a pagination link to another host", :invalid_pagination_link)
        end
      end

      path = uri.path.to_s.delete_prefix(BASE_URI.path)
      path = current_path if path.blank?
      path = "/#{path}" unless path.start_with?("/")

      [ path, Rack::Utils.parse_query(uri.query.to_s) ]
    rescue URI::InvalidURIError
      raise Error.new("Starling returned an invalid pagination link", :invalid_pagination_link)
    end

    def with_retries(operation_name, max_retries: MAX_RETRIES)
      retries = 0

      begin
        yield
      rescue *RETRYABLE_ERRORS => e
        retries += 1

        if retries <= max_retries
          delay = calculate_retry_delay(retries)
          Rails.logger.warn(
            "Starling API: #{operation_name} failed (attempt #{retries}/#{max_retries}): " \
            "#{e.class}. Retrying in #{delay}s..."
          )
          sleep(delay)
          retry
        else
          Rails.logger.error "Starling API: #{operation_name} failed after #{max_retries} retries: #{e.class}"
          raise Error.new("Network error after #{max_retries} retries: #{e.class}", :network_error)
        end
      end
    end

    def calculate_retry_delay(retry_count)
      base_delay = INITIAL_RETRY_DELAY * (2**(retry_count - 1))
      jitter = base_delay * rand * 0.25
      [ base_delay + jitter, 30 ].min
    end

    def auth_headers
      {
        "Authorization" => "Bearer #{@api_key}",
        "Accept" => "application/json"
      }
    end

    # Response bodies hold personal transaction data, so they never reach an error message.
    def handle_response(response)
      case response.code
      when 200, 201
        JSON.parse(response.body, symbolize_names: true)
      when 400
        raise Error.new("Starling rejected the request (400)", :bad_request)
      when 401
        raise AuthenticationError.new("Invalid credentials", :unauthorized)
      when 403
        raise AuthenticationError.new("Access forbidden - check the token's permissions", :access_forbidden)
      when 404
        raise Error.new("Resource not found", :not_found)
      when 500..599
        raise Error.new("Starling server error (#{response.code}). Please try again later.", :server_error)
      else
        raise Error.new("Unexpected Starling response (#{response.code})", :unknown)
      end
    end

    def iso8601(value)
      value.to_time.utc.iso8601(3)
    end

    def encode(segment)
      ERB::Util.url_encode(segment.to_s)
    end
end
