require 'addressable/uri'
require 'json'
require 'open3'

# Validates blogs.json entries against a base revision. New entries must
# provide a site_url and a feed_url. Existing entries are only flagged if they
# lose or break a URL they already had, so legacy entries without a feed_url
# stay valid.
module NewEntryChecker
  REQUIRED_URLS = %w[site_url feed_url].freeze

  Issue = Struct.new(:title, :language, :category, :field, :message, keyword_init: true)

  module_function

  # Returns [issues, new_entry_count].
  def check(blogs_path, base_ref)
    head = JSON.parse(File.read(blogs_path))
    base = JSON.parse(read_base(blogs_path, base_ref))

    new, existing = partition_entries(head, base)
    issues = new.flat_map { |entry| check_entry(entry) } +
             existing.flat_map { |entry, base_site| check_entry(entry, base_site) }
    [issues, new.size]
  end

  def read_base(blogs_path, base_ref)
    out, err, status = Open3.capture3('git', 'show', "#{base_ref}:#{blogs_path}")
    abort "Could not read #{blogs_path} at #{base_ref}: #{err.strip}" unless status.success?

    out
  end

  # Keys used to pair head entries with base entries, most specific first:
  # 1. same language, category and site_url (unchanged entry)
  # 2. same title+author (category move or redirect-scan URL rewrite)
  # 3. same site_url (title or author edit)
  MATCH_KEYS = [
    ->(entry) { entry[:site]['site_url'] && [entry[:language], entry[:category], entry[:site]['site_url']] },
    ->(entry) { [entry[:site]['title'], entry[:site]['author']] },
    ->(entry) { entry[:site]['site_url'] }
  ].freeze

  # Returns [new_entries, [[existing_entry, base_site], ...]].
  #
  # Each base entry can be paired with at most one head entry. The same site
  # can be listed in several categories, so adding a known site to another
  # category leaves one head entry without a base partner, and it counts as new.
  def partition_entries(head, base)
    remaining_head = each_site(head)
    remaining_base = each_site(base)
    pairs = []

    MATCH_KEYS.each do |key|
      candidates = remaining_base.group_by(&key)
      candidates.delete(nil)
      used = {}.compare_by_identity

      remaining_head = remaining_head.reject do |entry|
        base_entry = candidates[key.call(entry)]&.shift
        next false unless base_entry

        used[base_entry] = true
        pairs << [entry, base_entry[:site]]
      end
      remaining_base = remaining_base.reject { |entry| used.key?(entry) }
    end

    [remaining_head, pairs]
  end

  def each_site(data)
    data.flat_map do |language|
      language['categories'].flat_map do |category|
        category['sites'].map do |site|
          { site: site, language: language['title'], category: category['title'] }
        end
      end
    end
  end

  # New entries (base_site nil) must have every required URL. Existing entries
  # may keep a missing legacy URL, but must not lose or break one they had.
  def check_entry(entry, base_site = nil)
    site = entry[:site]
    fields = base_site ? REQUIRED_URLS.select { |field| url_problem(base_site[field]).nil? } : REQUIRED_URLS
    missing = base_site ? 'was present before and must not be removed' : 'is required for new entries'

    fields.filter_map do |field|
      message = url_problem(site[field], missing: missing)
      next unless message

      Issue.new(title: site['title'], language: entry[:language], category: entry[:category],
                field: field, message: "#{field} #{message}")
    end
  end

  # Uses Addressable, like the json-schema "uri" format, so URLs with
  # non-ASCII hosts or paths are accepted.
  def url_problem(value, missing: 'is required for new entries')
    return missing if value.nil? || value.to_s.strip.empty?

    uri = Addressable::URI.parse(value)
    valid = %w[http https].include?(uri.scheme&.downcase) && uri.host && !uri.host.empty?
    return 'must be an http(s) URL' unless valid

    nil
  rescue Addressable::URI::InvalidURIError, TypeError
    'is not a valid URL'
  end

  # GitHub Actions annotation, which is also readable in a local terminal.
  # The entry title only appears in the message, since property values would
  # need extra escaping of ',' and ':'.
  def render_annotation(issue)
    message = "#{issue.message} (#{issue.language} / #{issue.category} / #{issue.title})"
    escaped = message.gsub('%', '%25').gsub("\r", '%0D').gsub("\n", '%0A')
    "::error file=blogs.json,title=Invalid new entry::#{escaped}"
  end
end
