import SwiftUI

/// Drawing for the Howto's "Private Networks" topic: three kinds of VM process on one
/// network, and the owner process (`swiftvm network serve`) that keeps it alive.
struct PrivateNetworkDiagram: View {
    private let vmColor = Color.blue
    private let networkColor = Color.green
    private let ownerColor = Color.orange

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            drawing
            Divider()
            steps
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Diagram: VMs in the app, under swiftvm and under Vagrant each have a NIC on the "
            + "private network. The owner process, swiftvm network serve, creates the network and keeps it alive.")
    }

    // MARK: - Drawing

    private var drawing: some View {
        VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: 10) {
                vm(icon: "macwindow", title: "SwiftVM app", subtitle: "VM in a window")
                vm(icon: "terminal", title: "swiftvm run", subtitle: "headless VM")
                vm(icon: "shippingbox", title: "Vagrant", subtitle: "machine")
            }
            bus
            HStack(alignment: .top, spacing: 10) {
                VStack(spacing: 0) {
                    link(ownerColor, caption: "creates it and keeps it alive")
                    owner
                    link(.secondary, caption: "writes the network's handle", dashed: true)
                }
                .frame(maxWidth: .infinity)
                VStack(spacing: 0) {
                    link(networkColor, caption: "is on it too")
                    mac
                }
                .frame(maxWidth: 150)
            }
            stateDirectory
        }
    }

    private func vm(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(vmColor)
                    .frame(height: 20)
                Text(title)
                    .font(.caption.bold())
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("eth1")
                    .font(.system(.caption2, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(networkColor.opacity(0.25), in: Capsule())
                    .padding(.top, 2)
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(vmColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(vmColor.opacity(0.45)))
            Rectangle()
                .fill(networkColor)
                .frame(width: 2, height: 14)
        }
    }

    private var bus: some View {
        HStack(spacing: 6) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
            Text("Private network “bench”")
                .font(.caption.bold())
            Text("· a vmnet network, one shared Ethernet segment")
                .font(.caption2)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .foregroundStyle(.white)
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .background(networkColor.opacity(0.85), in: RoundedRectangle(cornerRadius: 6))
    }

    /// A vertical connector with its caption beside it.
    private func link(_ color: Color, caption: String, dashed: Bool = false) -> some View {
        HStack(spacing: 6) {
            Line()
                .stroke(color, style: StrokeStyle(lineWidth: 2, dash: dashed ? [4, 3] : []))
                .frame(width: 2, height: 26)
            Text(caption)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }

    private var owner: some View {
        VStack(spacing: 3) {
            Label("Owner process", systemImage: "gearshape.2.fill")
                .font(.caption.bold())
                .foregroundStyle(ownerColor)
            Text("swiftvm network serve bench")
                .font(.system(.caption, design: .monospaced))
            Text("one per network · started on demand")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity)
        .background(ownerColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ownerColor.opacity(0.6), lineWidth: 1.5))
    }

    private var mac: some View {
        VStack(spacing: 3) {
            Image(systemName: "laptopcomputer")
                .font(.title3)
                .foregroundStyle(.secondary)
            Text("The Mac")
                .font(.caption.bold())
            Text("bridge interface")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.2)))
    }

    private var stateDirectory: some View {
        VStack(spacing: 3) {
            Label("State directory", systemImage: "folder")
                .font(.caption.bold())
            Text("~/Library/Application Support/SwiftVM/networks/bench/")
                .font(.system(.caption2, design: .monospaced))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text("Each VM process reads the handle here to join, and holds a lock while it uses the network.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(Color.primary.opacity(0.3), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
    }

    // MARK: - Steps

    private var steps: some View {
        VStack(alignment: .leading, spacing: 6) {
            step(1, "The first VM that names the network starts. No owner is running, so its process starts one.")
            step(2, "The owner creates the network and writes its handle to the state directory.")
            step(3, "Every VM that names the network reads the handle and puts its NIC on the network.")
            step(4, "About 10 seconds after the last VM has stopped, the owner exits and the network is gone.")
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "\(number).circle.fill")
                .foregroundStyle(ownerColor)
            Text(text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A vertical line through the middle of its frame.
private struct Line: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        return path
    }
}
