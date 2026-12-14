import RelayCore
import SwiftUI

// MARK: - Layout & Surface Tokens

struct RelayPageContainer<Content: View>: View {
  let content: Content

  init(@ViewBuilder content: () -> Content) {
    self.content = content()
  }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        content
      }
      .padding(24)
      .frame(maxWidth: 880, alignment: .leading)
      .frame(maxWidth: .infinity, alignment: .center)
    }
    .background(Color(nsColor: .windowBackgroundColor))
  }
}

struct RelayPageHeader<Trailing: View>: View {
  let title: String
  let subtitle: String
  let trailing: Trailing

  init(
    title: String,
    subtitle: String,
    @ViewBuilder trailing: () -> Trailing = { EmptyView() }
  ) {
    self.title = title
    self.subtitle = subtitle
    self.trailing = trailing()
  }

  var body: some View {
    HStack(alignment: .center, spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text(title)
          .font(.title2.weight(.semibold))
        Text(subtitle)
          .font(.callout)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 12)
      trailing
    }
  }
}

struct RelayCard<Content: View>: View {
  let title: String?
  let subtitle: String?
  let systemImage: String?
  let tint: Color
  let content: Content

  init(
    title: String? = nil,
    subtitle: String? = nil,
    systemImage: String? = nil,
    tint: Color = .accentColor,
    @ViewBuilder content: () -> Content
  ) {
    self.title = title
    self.subtitle = subtitle
    self.systemImage = systemImage
    self.tint = tint
    self.content = content()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      if let title {
        HStack(spacing: 10) {
          if let systemImage {
            RelayIconBadge(systemImage: systemImage, tint: tint, size: 28)
          }
          VStack(alignment: .leading, spacing: 2) {
            Text(title)
              .font(.headline)
            if let subtitle, !subtitle.isEmpty {
              Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
          Spacer()
        }
      }
      content
    }
    .padding(16)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 12, style: .continuous)
        .stroke(Color(nsColor: .separatorColor).opacity(0.55), lineWidth: 1)
    )
  }
}

struct RelayIconBadge: View {
  let systemImage: String
  var tint: Color = .accentColor
  var size: CGFloat = 34

  var body: some View {
    ZStack {
      RoundedRectangle(cornerRadius: max(6, size * 0.26), style: .continuous)
        .fill(tint.opacity(0.14))
      Image(systemName: systemImage)
        .font(.system(size: size * 0.45, weight: .semibold))
        .foregroundStyle(tint)
    }
    .frame(width: size, height: size)
  }
}

struct RelayPill: View {
  let text: String
  var tint: Color = .accentColor
  var systemImage: String? = nil

  var body: some View {
    HStack(spacing: 4) {
      if let systemImage {
        Image(systemName: systemImage)
          .font(.system(size: 10, weight: .semibold))
      }
      Text(text)
        .font(.caption2.weight(.semibold))
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 3)
    .background(tint.opacity(0.14), in: Capsule())
    .foregroundStyle(tint)
  }
}

struct RelayLabeledInput<Field: View>: View {
  let label: String
  var caption: String? = nil
  let field: Field

  init(
    _ label: String,
    caption: String? = nil,
    @ViewBuilder field: () -> Field
  ) {
    self.label = label
    self.caption = caption
    self.field = field()
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      Text(label)
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
      field
        .labelsHidden()
        .textFieldStyle(.roundedBorder)
      if let caption, !caption.isEmpty {
        Text(caption)
          .font(.caption2)
          .foregroundStyle(.tertiary)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }
}

struct RelayMetricTile: View {
  let title: String
  let value: String
  var tint: Color = .primary
  var systemImage: String? = nil

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(spacing: 5) {
        if let systemImage {
          Image(systemName: systemImage)
            .font(.caption2)
            .foregroundStyle(tint == .primary ? Color.secondary : tint)
        }
        Text(title)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      Text(value)
        .font(.title2.weight(.semibold).monospacedDigit())
        .foregroundStyle(tint)
    }
    .padding(12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(Color(nsColor: .windowBackgroundColor).opacity(0.7))
    )
    .overlay(
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .stroke(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1)
    )
  }
}

// MARK: - Destination Style Helpers

extension DestinationKind {
  var systemImage: String {
    switch self {
    case .immich: return "sparkles.rectangle.stack"
    case .smbNAS: return "server.rack"
    case .localVolume: return "externaldrive"
    case .s3Compatible: return "cloud"
    case .restic: return "shippingbox"
    }
  }

  var tintColor: Color {
    switch self {
    case .immich: return .blue
    case .smbNAS: return .indigo
    case .localVolume: return .teal
    case .s3Compatible: return .orange
    case .restic: return .purple
    }
  }

  var shortTagline: String {
    switch self {
    case .immich: return "Direct REST API, LAN/Tailscale failover, Live Photos & Faces"
    case .smbNAS: return "Auto-mounted NFS or SMB share with sticky failover"
    case .localVolume: return "External USB/Thunderbolt APFS drive locked by UUID"
    case .s3Compatible: return "AWS S3, Backblaze B2, or Cloudflare R2 via SigV4"
    case .restic: return "Encrypted deduplicated snapshot repository"
    }
  }
}
