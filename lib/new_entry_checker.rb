require 'json'
require 'open3'
require 'uri'

# Validates entries that are newly added to blogs.json (compared to a base
# revision). New entries must provide a site_url and a feed_url. Existing
# entries are never flagged, so legacy entries without a feed_url stay valid.
module NewEntryChecker
  REQUIRED_URLS = %w[site_url feed_url].freeze

  Issue = Struct.new(:title, :language, :category, :field, :message, keyword_init: true)

  module_function

  # Returns [issues, new_entry_count].
  def check(blogs_path, base_ref)
    head = JSON.parse(File.read(blogs_path))
    base = JSON.parse(read_base(blogs_path, base_ref))

    entries = new_entries(head, base)
    issues = entries.flat_map { |entry| check_entry(entry) }
    [issues, entries.size]
  end

  def read_base(blogs_path, base_ref)
    out, err, status = Open3.capture3('git', 'show', "#{base_ref}:#{blogs_path}")
    abort "Could not read #{blogs_path} at #{base_ref}: #{err.strip}" unless status.success?

    out
  end

  # An entry is "existing" if its site_url OR its title+author pair is present
  # in the base. site_url alone is not unique (the same site can be listed in
  # several categories), and matching on either field means that category moves
  # and redirect-scan URL rewrites are not mistaken for new entries.
  def new_entries(head, base)
    base_sites = each_site(base).map { |entry| entry[:site] }
    known_urls = base_sites.map { |site| site['site_url'] }.compact.to_set
    known_names = base_sites.map { |site| [site['title'], site['author']] }.to_set

    each_site(head).reject do |entry|
      site = entry[:site]
      known_urls.include?(site['site_url']) || known_names.include?([site['title'], site['author']])
    end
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

  def check_entry(entry)
    site = entry[:site]

    REQUIRED_URLS.filter_map do |field|
      message = url_problem(site[field])
      next unless message

      Issue.new(title: site['title'], language: entry[:language], category: entry[:category],
                field: field, message: "#{field} #{message}")
    end
  end

  def url_problem(value)
    return 'is required for new entries' if value.nil? || value.to_s.strip.empty?

    uri = URI.parse(value)
    return 'must be an http(s) URL' unless uri.is_a?(URI::HTTP) && uri.host && !uri.host.empty?

    nil
  rescue URI::InvalidURIError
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
