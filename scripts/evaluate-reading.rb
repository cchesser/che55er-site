#!/usr/bin/env ruby
# frozen_string_literal: true

# Verify the pinned cover URLs in data/reading.yaml. For entries without a
# working cover URL, --resolve evaluates Google Books, Open Library, and
# Libby/OverDrive CDN and optionally persists the first working result with --write.
#
# Usage:
#   scripts/evaluate-reading.rb
#   scripts/evaluate-reading.rb --storygraph --write
#   scripts/evaluate-reading.rb --hardcover --write
#   scripts/evaluate-reading.rb --goodreads --write
#
# A Libby/OverDrive cover URL is the preferred source: add it as `cover_url`
# when available. The resolver only uses public catalog fallbacks for records
# that do not already have a usable pinned URL.
#--download-covers  Download cover images from Libby CDN and save them locally.
#--cover-dir        Directory to save downloaded covers (default: static/covers)

require 'json'
require 'net/http'
require 'optparse'
require 'timeout'
require 'uri'
require 'yaml'

options = { data: 'data/reading.yaml', jobs: 8, resolve: false, write: false, limit: nil, download_covers: false, cover_dir: 'static/covers', goodreads: false, goodreads_delay: 2.0, storygraph: false, storygraph_delay: 1.0, hardcover: false, hardcover_delay: 1.0 }
OptionParser.new do |parser|
  parser.banner = 'Usage: evaluate-reading.rb [options]'
  parser.on('--data PATH', 'YAML reading data file') { |value| options[:data] = value }
  parser.on('--jobs COUNT', Integer, 'Concurrent URL checks (default: 8)') { |value| options[:jobs] = value }
  parser.on('--resolve', 'Try Google Books, then Open Library for broken/missing URLs') { options[:resolve] = true }
  parser.on('--write', 'Save successful --resolve choices into the YAML file') { options[:write] = true }
  parser.on('--limit COUNT', Integer, 'Check only the first COUNT books (useful while testing)') { |value| options[:limit] = value }
  parser.on('--download-covers', 'Download cover images from Libby CDN and save them locally') { options[:download_covers] = true }
  parser.on('--cover-dir DIR', 'Directory to save downloaded covers (default: static/covers)') { |value| options[:cover_dir] = value }
  parser.on('--goodreads', 'Validate Goodreads ISBN redirects and pinned Goodreads IDs') { options[:goodreads] = true }
  parser.on('--goodreads-delay SECONDS', Float, 'Minimum delay between Goodreads requests (default: 2)') { |value| options[:goodreads_delay] = value }
  parser.on('--storygraph', 'Look up StoryGraph IDs by ISBN') { options[:storygraph] = true }
  parser.on('--storygraph-delay SECONDS', Float, 'Delay between StoryGraph requests (default: 1)') { |value| options[:storygraph_delay] = value }
  parser.on('--hardcover', 'Look up Hardcover IDs by book title') { options[:hardcover] = true }
  parser.on('--hardcover-delay SECONDS', Float, 'Delay between Hardcover requests (default: 1)') { |value| options[:hardcover_delay] = value }
end.parse!

abort '--jobs must be at least 1' if options[:jobs] < 1
abort '--goodreads-delay must not be negative' if options[:goodreads_delay].negative?
abort '--write requires --resolve, --goodreads, --storygraph, or --hardcover' if options[:write] && !options[:resolve] && !options[:goodreads] && !options[:storygraph] && !options[:hardcover]
abort '--storygraph-delay must not be negative' if options[:storygraph_delay].negative?
abort '--hardcover-delay must not be negative' if options[:hardcover_delay].negative?

data = YAML.safe_load(File.read(options[:data]), aliases: false)
abort "No years found in #{options[:data]}" unless data.is_a?(Hash) && data['years'].is_a?(Hash)

books = data['years'].flat_map { |year, entries| entries.map { |book| [year, book] } }
books = books.first(options[:limit]) if options[:limit]

def request(url, method: :head, redirects: 4, range: false)
  uri = URI(url.to_s.gsub('{', '%7B').gsub('}', '%7D'))
  raise 'only HTTP(S) URLs are supported' unless %w[http https].include?(uri.scheme)

  response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https',
                             open_timeout: 8, read_timeout: 12) do |http|
    request = method == :head ? Net::HTTP::Head.new(uri.request_uri) : Net::HTTP::Get.new(uri.request_uri)
    request['User-Agent'] = 'che55er-reading-cover-check/1.0'
    request['Range'] = 'bytes=0-1' if range
    http.request(request)
  end
  if response.is_a?(Net::HTTPRedirection) && redirects.positive?
    return request(URI.join(uri, response['location']).to_s, method: method, redirects: redirects - 1, range: range)
  end
  response
end

def hardcover_search(title, api_key)
  uri = URI('https://api.hardcover.app/v1/graphql')
  payload = {
    query: 'query SearchBooks($term: String!) { search(query: $term, query_type: "Book", per_page: 25, page: 1) { results } }',
    variables: { term: title }
  }
  http_request = Net::HTTP::Post.new(uri.request_uri)
  http_request['Authorization'] = api_key.match?(/\ABearer\s/i) ? api_key : "Bearer #{api_key}"
  http_request['Content-Type'] = 'application/json'
  http_request['Accept'] = 'application/json'
  http_request['User-Agent'] = 'che55er-reading-metadata/1.0'
  http_request.body = JSON.generate(payload)

  response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 8, read_timeout: 30) do |http|
    http.request(http_request)
  end
  raise "Hardcover API HTTP #{response.code}: #{response.body.to_s[0, 300]}" unless response.is_a?(Net::HTTPSuccess)

  body = JSON.parse(response.body)
  raise "Hardcover GraphQL error: #{body['errors'].map { |error| error['message'] }.join('; ')}" if body['errors']

  search = body.fetch('data', {}).fetch('search', nil)
  results = search.is_a?(Hash) ? search['results'] : search
  results = JSON.parse(results) while results.is_a?(String)
  if results.is_a?(Hash)
    results = results['hits']&.map { |hit| hit.is_a?(Hash) ? (hit['document'] || hit) : hit }
  elsif !results.nil? && !results.is_a?(Array)
    raise "Unexpected Hardcover search response shape: #{results.class}"
  end
  results = (results || []).map { |result| result.is_a?(String) ? JSON.parse(result) : result }
  unless results.all? { |result| result.is_a?(Hash) }
    shape = results.map { |result| result.class }.uniq.join(', ')
    raise "Unexpected Hardcover search result shape: #{shape}"
  end
  results
end

def normalized_book_text(value)
  value.to_s.downcase.gsub(/[^a-z0-9]+/, ' ').strip
end

hardcover_failed = []
hardcover_changed = 0
if options[:hardcover]
  api_key = ENV['HARDCOVER_API_KEY'].to_s.strip
  abort 'Set HARDCOVER_API_KEY in the environment (for example, inject it with envsec) to use --hardcover' if api_key.empty?

  books.each_with_index do |(year, book), index|
    next if book['hardcover_id']

    title = book['title'].to_s
    begin
      results = hardcover_search(title, api_key)
      normalized_title = normalized_book_text(title)
      exact_title = results.select do |result|
        result_title = normalized_book_text(result['title'])
        result_title == normalized_title || result_title.start_with?("#{normalized_title} ")
      end
      author = normalized_book_text(book['author'])
      exact_author = exact_title.select do |result|
        Array(result['author_names']).any? { |name| normalized_book_text(name) == author }
      end
      match = exact_author.first || (exact_title.one? ? exact_title.first : nil)
      id = match && match['slug']
      if id
        book['hardcover_id'] = id if options[:write]
        hardcover_changed += 1 if options[:write]
        puts "[Hardcover #{index + 1}/#{books.length}] #{year} — #{title}: #{id}"
      else
        candidates = results.first(3).map do |result|
          "#{result['title'].inspect} by #{result['author_names'].inspect}"
        end
        detail = results.empty? ? 'no book results' : "no unique exact title and author match; candidates: #{candidates.join(' | ')}"
        hardcover_failed << { year: year, book: book, detail: detail }
        warn "[Hardcover #{index + 1}/#{books.length}] #{year} — #{title}: #{detail}"
      end
    rescue StandardError => error
      hardcover_failed << { year: year, book: book, detail: error.message }
      warn "[Hardcover #{index + 1}/#{books.length}] #{year} — #{title}: #{error.message}"
    end
    sleep options[:hardcover_delay] if index < books.length - 1
  end
  puts "Checked #{books.length} Hardcover lookup(s): #{books.length - hardcover_failed.length} found, #{hardcover_failed.length} unresolved."
end

def image_url?(url)
  # Use a ranged GET instead of HEAD. Some image CDNs respond differently to
  # HEAD, while browsers always fetch covers with GET. The two-byte range keeps
  # the validation inexpensive without weakening the content-type check.
  response = request(url, method: :get, range: true)
  [200, 206].include?(response.code.to_i) && response['content-type'].to_s.start_with?('image/')
rescue StandardError
  false
end

def google_cover(book)
  queries = ["isbn:#{book['isbn']}", "intitle:\"#{book['title']}\" inauthor:\"#{book['author']}\""]
  queries.each do |query|
    uri = URI('https://www.googleapis.com/books/v1/volumes')
    params = { q: query, maxResults: 1, projection: 'lite' }
    params[:key] = ENV['GOOGLE_BOOKS_API_KEY'] if ENV['GOOGLE_BOOKS_API_KEY'] && !ENV['GOOGLE_BOOKS_API_KEY'].empty?
    uri.query = URI.encode_www_form(params)
    response = request(uri.to_s, method: :get)
    next unless response.is_a?(Net::HTTPSuccess)

    item = JSON.parse(response.body).fetch('items', []).first
    image_links = item&.dig('volumeInfo', 'imageLinks')
    next unless image_links

    return image_links['large'] || image_links['medium'] || image_links['small'] || image_links['thumbnail']
  rescue JSON::ParserError
    next
  end
  nil
end

def fallback_candidates(book)
  candidates = []
  google = google_cover(book)
  candidates << ['Google Books', google] if google
  candidates << ['Open Library', "https://covers.openlibrary.org/b/isbn/#{URI.encode_www_form_component(book['isbn'])}-L.jpg?default=false"] if book['isbn']
  candidates
end

queue = Queue.new
books.each { |entry| queue << entry }
results = []
lock = Mutex.new

workers = Array.new(options[:jobs]) do
  Thread.new do
    loop do
      year, book = queue.pop(true)
      url = book['cover_url']
      valid = url.is_a?(String) && image_url?(url)
      lock.synchronize { results << { year: year, book: book, valid: valid } }
    rescue ThreadError
      break
    end
  end
end
workers.each(&:join)

failed = results.reject { |result| result[:valid] }
puts "Checked #{results.length} pinned cover URL(s): #{results.length - failed.length} valid, #{failed.length} missing or unreachable."

changed = 0
if options[:resolve] && failed.any?
  puts "\nResolving #{failed.length} missing cover(s) (Google Books, then Open Library):"
  failed.each do |result|
    book = result[:book]
    winner = fallback_candidates(book).find do |source, candidate|
      # Open Library limits ISBN cover requests, so pace this fallback.
      sleep 3.1 if source == 'Open Library'
      image_url?(candidate)
    end
    if winner
      source, url = winner
      puts "  #{result[:year]} — #{book['title']}: #{source}"
      if options[:write]
        book['cover_url'] = url
        changed += 1
      end
    else
      warn "  #{result[:year]} — #{book['title']}: no usable candidate"
    end
  end
end

goodreads_failed = []
goodreads_changed = 0
if options[:goodreads]
  GOODREADS_RETRYABLE_CODES = [429, 500, 502, 503, 504].freeze

  def goodreads_result(book, delay:, logger: nil)
    path = if book['goodreads_id']
             "/book/show/#{URI.encode_www_form_component(book['goodreads_id'].to_s)}"
           else
             "/book/isbn/#{URI.encode_www_form_component(book['isbn'].to_s)}"
           end
    uri = URI("https://www.goodreads.com#{path}")

    # Goodreads is sensitive to bulk traffic. Keep this request chain serial,
    # pace redirects as well as books, and retry only transient failures.
    attempts = 0
    redirects = 0
    requested = false
    request_delay = delay
    loop do
      logger&.call("    waiting #{format('%.1f', request_delay)}s before next Goodreads request") if requested
      sleep request_delay if requested
      logger&.call("    requesting #{uri}")
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 8, read_timeout: 12) do |http|
        http_request = Net::HTTP::Get.new(uri.request_uri)
        http_request['User-Agent'] = 'che55er-reading-validator/1.0'
        http_request['Accept'] = 'text/html,application/xhtml+xml'
        http.request(http_request)
      end
      requested = true

      if response.is_a?(Net::HTTPSuccess)
        id = uri.path[%r{/book/show/(\d+)}, 1]
        return [!id.nil?, id, uri.to_s, response.code]
      end

      if response.is_a?(Net::HTTPRedirection)
        return [false, nil, uri.to_s, 'redirect missing location'] unless response['location']
        redirects += 1
        return [false, nil, uri.to_s, 'redirect limit exceeded'] if redirects > 5

        uri = URI.join(uri, response['location'])
        attempts = 0
        next
      end

      code = response.code.to_i
      attempts += 1
      if GOODREADS_RETRYABLE_CODES.include?(code) && attempts < 4
        retry_after = response['retry-after'].to_f
        request_delay = [delay, retry_after, 2**attempts].max
        logger&.call("    received #{response.code}; retrying in #{format('%.1f', request_delay)}s (attempt #{attempts + 1}/4)")
        next
      end

      return [false, nil, uri.to_s, response.code]
    end
  rescue StandardError => error
    [false, nil, uri&.to_s, error.message]
  end

  goodreads_results = []
  books.each_with_index do |(year, book), index|
    progress = index + 1
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    puts "[Goodreads #{progress}/#{books.length}] Checking #{year} — #{book['title']}"
    valid, id, final_url, detail = goodreads_result(
      book,
      delay: options[:goodreads_delay],
      logger: ->(message) { puts "[Goodreads #{progress}/#{books.length}] #{message}" }
    )
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
    goodreads_results << { year: year, book: book, valid: valid, id: id, final_url: final_url, detail: detail }
    outcome = valid ? "valid (#{final_url})" : "unresolved (#{detail})"
    puts "[Goodreads #{progress}/#{books.length}] Finished in #{format('%.1f', elapsed)}s: #{outcome}"
    puts "[Goodreads #{progress}/#{books.length}] Waiting #{format('%.1f', options[:goodreads_delay])}s before the next book" if index < books.length - 1
    sleep options[:goodreads_delay] if index < books.length - 1
  end

  goodreads_failed = goodreads_results.reject { |result| result[:valid] }
  goodreads_results.select { |result| result[:valid] && result[:book]['goodreads_id'].nil? }.each do |result|
    next unless options[:write]

    result[:book]['goodreads_id'] = result[:id]
    goodreads_changed += 1
  end
  puts "Checked #{goodreads_results.length} Goodreads link(s): #{goodreads_results.length - goodreads_failed.length} valid, #{goodreads_failed.length} unresolved."
  goodreads_failed.each do |result|
    warn "  #{result[:year]} — #{result[:book]['title']} (ISBN #{result[:book]['isbn']}): #{result[:detail]}"
  end
end

storygraph_failed = []
storygraph_changed = 0
if options[:storygraph]
  storygraph_results = []
  books.each_with_index do |(year, book), index|
    next if book['storygraph_id']

    isbn = book['isbn'].to_s
    begin
      id = nil
      detail = 'no book result'
      [isbn, book['title'].to_s].reject(&:empty?).each_with_index do |term, search_index|
        uri = URI('https://app.thestorygraph.com/browse')
        uri.query = URI.encode_www_form(search_term: term)
        response = request(uri.to_s, method: :get)
        # Search results link to /books/<UUID>. Use the first such result.
        id = response.body.to_s[%r{href=["'](?:https?://app\.thestorygraph\.com)?/books/([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})}i, 1] if response.is_a?(Net::HTTPSuccess)
        detail = response.is_a?(Net::HTTPResponse) ? "HTTP #{response.code}; no book result for #{term.inspect}" : "request failed for #{term.inspect}"
        break if id
        sleep options[:storygraph_delay] if search_index.zero? && !book['title'].to_s.empty?
      end
      if id
        book['storygraph_id'] = id if options[:write]
        storygraph_changed += 1 if options[:write]
        storygraph_results << true
        puts "[StoryGraph #{index + 1}/#{books.length}] #{year} — #{book['title']}: #{id}"
      else
        storygraph_failed << { year: year, book: book, detail: detail }
        warn "[StoryGraph #{index + 1}/#{books.length}] #{year} — #{book['title']}: #{detail}"
      end
    rescue StandardError => error
      storygraph_failed << { year: year, book: book, detail: error.message }
      warn "[StoryGraph #{index + 1}/#{books.length}] #{year} — #{book['title']}: #{error.message}"
    end
    sleep options[:storygraph_delay] if index < books.length - 1
  end
  puts "Checked #{books.length} StoryGraph lookup(s): #{books.length - storygraph_failed.length} found, #{storygraph_failed.length} unresolved."
end

if options[:write] && (changed.positive? || goodreads_changed.positive? || storygraph_changed.positive? || hardcover_changed.positive?)
  File.write(options[:data], YAML.dump(data))
  puts "\nUpdated #{options[:data]} with #{changed} cover URL(s), #{goodreads_changed} Goodreads ID(s), #{storygraph_changed} StoryGraph ID(s), and #{hardcover_changed} Hardcover ID(s)."
end

# Download cover images from Libby CDN if requested
if options[:download_covers]
  require 'net/http'
  require 'uri'
  require 'fileutils'

  cover_dir = options[:cover_dir]
  FileUtils.mkdir_p(cover_dir)

  def libby_cover_url(isbn, size: 'large')
    # Libby/OverDrive CDN pattern for cover images.
    # Supports sizes: thumbnail, medium, large
    "https://c.overdrive.com/libby/covers/#{size}/#{isbn}-#{size[0].upcase}#{size[1..]-'L'}.jpg"
  end

  def download_image(url, dest_path)
    uri = URI(url)
    Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 8, read_timeout: 12) do |http|
      request = Net::HTTP::Get.new(uri.request_uri)
      request['User-Agent'] = 'che55er-reading-covers/1.0'
      response = http.request(request)
      if response.is_a?(Net::HTTPSuccess) && response['content-type'].to_s.start_with?('image/')
        File.write(dest_path, response.body)
        true
      else
        false
      end
    end
  rescue StandardError => e
    warn "Failed to download #{url}: #{e.message}"
    false
  end

  # Build a map of year -> books from the data
  data = YAML.safe_load(File.read(options[:data]), aliases: false)
  books = data['years'].flat_map { |year, entries| entries.map { |book| [year, book] } }

  downloaded = 0
  skipped = 0

  books.each do |year, book|
    next unless book['isbn']

    isbn = book['isbn'].to_s
    # Try large cover first, then medium, then thumbnail
    cover_url = nil
    %w[large medium thumbnail].each do |size|
      url = libby_cover_url(isbn, size: size)
      if download_image(url, "#{cover_dir}/#{year}-#{File.basename(url, '.jpg')}")
        cover_url = url
        break
      else
        skipped += 1
      end
    end

    if cover_url
      book['cover_url'] = cover_url
      downloaded += 1
      puts "  #{year} — #{book['title']}: downloaded cover from Libby CDN"
    else
      puts "  #{year} — #{book['title']}: could not download cover from Libby CDN"
    end
  end

  if downloaded.positive?
    File.write(options[:data], YAML.dump(data))
    puts "\nDownloaded #{downloaded} cover image(s) and updated #{options[:data]}."
  else
    puts "\nNo cover images were downloaded from Libby CDN."
  end
end

all_covers_resolved = failed.empty? || (options[:write] && changed == failed.length)
exit(all_covers_resolved && goodreads_failed.empty? && storygraph_failed.empty? && hardcover_failed.empty? ? 0 : 1)
