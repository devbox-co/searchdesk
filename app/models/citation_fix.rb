class CitationFix < ApplicationRecord
  belongs_to :site
  belongs_to :source_snapshot
  belongs_to :marked_by, class_name: "User", optional: true
end
